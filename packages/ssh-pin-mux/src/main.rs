//! `ssh-pin-mux`: race-free, zero-GUI terminal PTY mux and `SSH_ASKPASS`
//! companion for OpenSSH FIDO2 (`-O verify-required`) keys with remote
//! `pam_rssh` `sudo`.
//!
//! Architecture:
//! - Spawns a private per-session `ssh-agent -D -a <dir>/agent.sock` with
//!   `PR_SET_PDEATHSIG(SIGTERM)`, `SSH_ASKPASS=<dir>/ssh-pin-askpass`,
//!   `SSH_ASKPASS_REQUIRE=force`, `DISPLAY=none`, and `SSH_PIN_SOCK=<dir>/pin.sock`.
//! - Runs the wrapped command (e.g. `ssh`) inside a PTY and proxies stdin,
//!   stdout, and `SIGWINCH`.
//! - When `ssh-agent` invokes `ssh-pin-askpass`:
//!   - `SSH_ASKPASS_PROMPT=none` prints a display-only notification without
//!     pausing stdin (so `ssh-agent` keeps waiting on the YubiKey touch).
//!   - Otherwise, `ssh-pin-mux` pauses `stdin -> ssh` (and buffers
//!     `ssh -> stdout`), reads the PIN with no echo into a `Zeroizing` buffer,
//!     replies over the `SO_PEERCRED`-verified `0600` Unix socket, wipes the
//!     buffer, and resumes normal SSH I/O.

use std::env;
use std::ffi::{CStr, CString};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::mem::{self, MaybeUninit};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::thread;
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

const MAX_PROMPT: usize = 512;
const MAX_PIN: usize = 256;
const OUT_BUF_CAP: usize = 65536;

static WINCH_PENDING: AtomicBool = AtomicBool::new(false);
static TERM_SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_winch(_sig: libc::c_int) {
    WINCH_PENDING.store(true, Ordering::SeqCst);
}

extern "C" fn on_term(sig: libc::c_int) {
    TERM_SIGNAL.store(sig, Ordering::SeqCst);
}

fn write_all_fd(fd: RawFd, mut buf: &[u8]) -> io::Result<()> {
    while !buf.is_empty() {
        let n = unsafe { libc::write(fd, buf.as_ptr().cast(), buf.len()) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
        buf = &buf[n as usize..];
    }
    Ok(())
}

fn peer_same_uid(stream: &UnixStream) -> bool {
    let mut cred = MaybeUninit::<libc::ucred>::zeroed();
    let mut len = mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            cred.as_mut_ptr().cast(),
            &mut len,
        )
    };
    if rc != 0 {
        return false;
    }
    let cred = unsafe { cred.assume_init() };
    cred.uid == unsafe { libc::geteuid() }
}

struct TermiosGuard {
    orig: libc::termios,
    active: bool,
}

impl TermiosGuard {
    fn enter_raw() -> io::Result<Self> {
        let mut orig = MaybeUninit::<libc::termios>::uninit();
        if unsafe { libc::tcgetattr(libc::STDIN_FILENO, orig.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let orig = unsafe { orig.assume_init() };
        let mut raw = orig;
        unsafe { libc::cfmakeraw(&mut raw) };
        if unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { orig, active: true })
    }

    fn orig(&self) -> &libc::termios {
        &self.orig
    }
}

impl Drop for TermiosGuard {
    fn drop(&mut self) {
        if self.active {
            unsafe {
                libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &self.orig);
            }
            self.active = false;
        }
    }
}

struct SessionGuard {
    dir: PathBuf,
    agent: Option<Child>,
}

impl Drop for SessionGuard {
    fn drop(&mut self) {
        if let Some(mut child) = self.agent.take() {
            unsafe {
                libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
            }
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) if Instant::now() < deadline => {
                        thread::sleep(Duration::from_millis(20));
                    }
                    _ => {
                        let _ = child.kill();
                        let _ = child.wait();
                        break;
                    }
                }
            }
        }
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn create_runtime_dir() -> io::Result<PathBuf> {
    let base = env::var_os("XDG_RUNTIME_DIR")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));

    for _ in 0..32 {
        let mut rnd = [0u8; 8];
        let got = unsafe { libc::getrandom(rnd.as_mut_ptr().cast(), rnd.len(), 0) };
        let suffix = if got == rnd.len() as isize {
            rnd.iter().map(|b| format!("{b:02x}")).collect::<String>()
        } else {
            format!(
                "{}-{}",
                std::process::id(),
                Instant::now().elapsed().as_nanos()
            )
        };
        let dir = base.join(format!("ssh-pin-{suffix}"));
        match DirBuilder::new().mode(0o700).create(&dir) {
            Ok(()) => {
                fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
                return Ok(dir);
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "cannot create unique runtime dir",
    ))
}

fn run_askpass(prompt: Option<&str>) -> i32 {
    let sock_path = match env::var_os("SSH_PIN_SOCK").filter(|s| !s.is_empty()) {
        Some(v) => v,
        None => {
            eprintln!("ssh-pin-askpass: SSH_PIN_SOCK is not set");
            return 1;
        }
    };
    let notify_only = env::var("SSH_ASKPASS_PROMPT").ok().as_deref() == Some("none");

    let mut stream = match UnixStream::connect(Path::new(&sock_path)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("ssh-pin-askpass: connect: {e}");
            return 1;
        }
    };

    let default_msg = if notify_only {
        "Confirm user presence"
    } else {
        "Enter PIN: "
    };
    let msg = prompt.filter(|s| !s.is_empty()).unwrap_or(default_msg);
    let mut trimmed = msg.trim_end_matches(['\r', '\n']).as_bytes();
    if trimmed.len() > MAX_PROMPT {
        trimmed = &trimmed[..MAX_PROMPT];
    }

    let mut frame = Vec::with_capacity(trimmed.len() + 2);
    frame.push(if notify_only { b'N' } else { b'P' });
    frame.extend_from_slice(trimmed);
    frame.push(b'\n');

    if stream.write_all(&frame).is_err() || stream.flush().is_err() {
        return 1;
    }
    if notify_only {
        return 0;
    }

    let mut resp = Zeroizing::new(Vec::with_capacity(MAX_PIN + 4));
    let mut chunk = [0u8; 64];
    while resp.len() < MAX_PIN + 4 {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                resp.extend_from_slice(&chunk[..n]);
                if resp.contains(&b'\n') {
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    chunk.iter_mut().for_each(|b| *b = 0);

    if resp.len() >= 2 && resp[0] == b'P' {
        let end = resp.iter().position(|&b| b == b'\n').unwrap_or(resp.len());
        let pin = &resp[1..end];
        if write_all_fd(libc::STDOUT_FILENO, pin).is_ok()
            && write_all_fd(libc::STDOUT_FILENO, b"\n").is_ok()
        {
            return 0;
        }
    }
    1
}

fn spawn_private_agent(
    askpass_link: &Path,
    agent_sock: &Path,
    pin_sock: &Path,
) -> io::Result<Child> {
    let agent_bin = env::var_os("SSH_PIN_AGENT_BIN")
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "ssh-agent".into());
    let debug = env::var_os("SSH_PIN_DEBUG").is_some_and(|s| !s.is_empty());

    let mut cmd = Command::new(agent_bin);
    cmd.arg("-D")
        .arg("-a")
        .arg(agent_sock)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(if debug {
            Stdio::inherit()
        } else {
            Stdio::null()
        })
        .env("SSH_ASKPASS", askpass_link)
        .env("SSH_ASKPASS_REQUIRE", "force")
        .env("SSH_PIN_SOCK", pin_sock)
        .env("DISPLAY", "none")
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("XAUTHORITY");

    unsafe {
        cmd.pre_exec(|| {
            // Ensure private ssh-agent dies even if ssh-pin-mux receives SIGKILL.
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM, 0, 0, 0);
            libc::setsid();
            Ok(())
        });
    }

    let mut child = cmd.spawn()?;
    for _ in 0..100 {
        if agent_sock.exists() {
            return Ok(child);
        }
        if let Ok(Some(status)) = child.try_wait() {
            return Err(io::Error::other(format!(
                "private ssh-agent exited early: {status}"
            )));
        }
        thread::sleep(Duration::from_millis(10));
    }
    let _ = child.kill();
    let _ = child.wait();
    Err(io::Error::new(
        io::ErrorKind::TimedOut,
        "timed out waiting for private ssh-agent socket",
    ))
}

fn spawn_pty_child(
    args: &[String],
    orig_tios: &libc::termios,
    agent_sock: &Path,
    askpass_link: &Path,
    pin_sock: &Path,
) -> io::Result<(OwnedFd, libc::pid_t)> {
    let mut ws = MaybeUninit::<libc::winsize>::zeroed();
    let wsp = if unsafe { libc::ioctl(libc::STDIN_FILENO, libc::TIOCGWINSZ, ws.as_mut_ptr()) } == 0
    {
        ws.as_mut_ptr()
    } else {
        std::ptr::null_mut()
    };

    let c_args: Vec<CString> = args
        .iter()
        .map(|a| CString::new(a.as_str()).map_err(|_| io::Error::other("invalid NUL in arg")))
        .collect::<io::Result<_>>()?;
    let mut c_ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    c_ptrs.push(std::ptr::null());

    let agent_c = CString::new(agent_sock.as_os_str().as_bytes())
        .map_err(|_| io::Error::other("invalid agent socket path"))?;
    let askpass_c = CString::new(askpass_link.as_os_str().as_bytes())
        .map_err(|_| io::Error::other("invalid askpass path"))?;
    let pin_c = CString::new(pin_sock.as_os_str().as_bytes())
        .map_err(|_| io::Error::other("invalid pin socket path"))?;

    let mut master: libc::c_int = -1;
    let pid = unsafe {
        libc::forkpty(
            &mut master,
            std::ptr::null_mut(),
            orig_tios as *const libc::termios as *mut libc::termios,
            wsp,
        )
    };
    if pid < 0 {
        return Err(io::Error::last_os_error());
    }
    if pid == 0 {
        unsafe {
            libc::setenv(c"SSH_AUTH_SOCK".as_ptr(), agent_c.as_ptr(), 1);
            libc::setenv(c"SSH_ASKPASS".as_ptr(), askpass_c.as_ptr(), 1);
            libc::setenv(c"SSH_PIN_SOCK".as_ptr(), pin_c.as_ptr(), 1);
            libc::execvp(c_ptrs[0], c_ptrs.as_ptr());
            let err = CStr::from_ptr(libc::strerror(*libc::__errno_location()));
            let _ = err;
            libc::_exit(127);
        }
    }
    let flags = unsafe { libc::fcntl(master, libc::F_GETFL) };
    if flags >= 0 {
        unsafe {
            libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
    let fd_flags = unsafe { libc::fcntl(master, libc::F_GETFD) };
    if fd_flags >= 0 {
        unsafe {
            libc::fcntl(master, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC);
        }
    }
    Ok((unsafe { OwnedFd::from_raw_fd(master) }, pid))
}

fn sync_winsize(pty_master: RawFd) {
    let mut ws = MaybeUninit::<libc::winsize>::zeroed();
    if unsafe { libc::ioctl(libc::STDIN_FILENO, libc::TIOCGWINSZ, ws.as_mut_ptr()) } == 0 {
        unsafe {
            libc::ioctl(pty_master, libc::TIOCSWINSZ, ws.as_ptr());
        }
    }
}

fn show_prompt(msg: &str) {
    let text = if msg.is_empty() { "Enter PIN:" } else { msg };
    let _ = write_all_fd(libc::STDOUT_FILENO, b"\r\n");
    let _ = write_all_fd(libc::STDOUT_FILENO, text.as_bytes());
    if let Some(last) = text.bytes().last() {
        if last == b':' {
            let _ = write_all_fd(libc::STDOUT_FILENO, b" ");
        } else if last != b' ' {
            let _ = write_all_fd(libc::STDOUT_FILENO, b": ");
        }
    }
}

fn preload_sk_stubs(agent_sock: &Path) -> io::Result<()> {
    let keys: Vec<PathBuf> =
        if let Some(spec) = env::var_os("SSH_PIN_KEYS").filter(|s| !s.is_empty()) {
            env::split_paths(&spec).filter(|p| p.is_file()).collect()
        } else if let Some(home) = env::var_os("HOME").filter(|s| !s.is_empty()) {
            let ssh_dir = PathBuf::from(home).join(".ssh");
            let mut found = Vec::new();
            if let Ok(entries) = fs::read_dir(&ssh_dir) {
                for entry in entries.flatten() {
                    let path = entry.path();
                    if !path.is_file() {
                        continue;
                    }
                    let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
                        continue;
                    };
                    if name.starts_with("id_") && name.contains("_sk") && !name.ends_with(".pub") {
                        found.push(path);
                    }
                }
            }
            found.sort();
            found
        } else {
            Vec::new()
        };

    if keys.is_empty() {
        return Ok(());
    }

    let add_bin = env::var_os("SSH_PIN_ADD_BIN")
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "ssh-add".into());
    let mut cmd = Command::new(add_bin);
    cmd.arg("-q")
        .args(&keys)
        .env("SSH_AUTH_SOCK", agent_sock)
        .env("SSH_ASKPASS_REQUIRE", "never")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let _ = cmd.status()?;
    Ok(())
}

fn run_mux(args: &[String]) -> io::Result<i32> {
    let is_tty =
        unsafe { libc::isatty(libc::STDIN_FILENO) == 1 && libc::isatty(libc::STDOUT_FILENO) == 1 };
    if !is_tty {
        let err = Command::new(&args[0]).args(&args[1..]).exec();
        return Err(err);
    }

    let self_exe = env::current_exe()?;
    let rdir = create_runtime_dir()?;
    let agent_sock = rdir.join("agent.sock");
    let pin_sock = rdir.join("pin.sock");
    let askpass_link = rdir.join("ssh-pin-askpass");
    std::os::unix::fs::symlink(&self_exe, &askpass_link)?;

    let listener = UnixListener::bind(&pin_sock)?;
    fs::set_permissions(&pin_sock, fs::Permissions::from_mode(0o600))?;
    listener.set_nonblocking(true)?;

    let agent = spawn_private_agent(&askpass_link, &agent_sock, &pin_sock)?;
    let _session = SessionGuard {
        dir: rdir,
        agent: Some(agent),
    };

    if let Some(add_err) = preload_sk_stubs(&agent_sock).err() {
        eprintln!("ssh-pin-mux: warning: failed to pre-load sk-* stubs: {add_err}");
    }

    let tios = TermiosGuard::enter_raw()?;
    let (pty_master, child_pid) =
        spawn_pty_child(args, tios.orig(), &agent_sock, &askpass_link, &pin_sock)?;
    let pty_fd = pty_master.as_raw_fd();
    let listen_fd = listener.as_raw_fd();

    unsafe {
        libc::signal(libc::SIGWINCH, on_winch as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_term as *const () as libc::sighandler_t);
        libc::signal(libc::SIGHUP, on_term as *const () as libc::sighandler_t);
    }

    let mut pin_stream: Option<UnixStream> = None;
    let mut reading_prompt = false;
    let mut reading_pin = false;
    let mut prompt_buf: Vec<u8> = Vec::with_capacity(MAX_PROMPT + 2);
    let mut pin_buf = Zeroizing::new(Vec::<u8>::with_capacity(MAX_PIN));
    let mut out_buf: Vec<u8> = Vec::with_capacity(4096);

    let mut pty_open = true;
    let mut stdin_open = true;
    let mut child_exited = false;
    let mut child_status: libc::c_int = 0;

    let flush_out = |out: &mut Vec<u8>| {
        if !out.is_empty() {
            let _ = write_all_fd(libc::STDOUT_FILENO, out);
            out.clear();
        }
    };

    while pty_open || !child_exited {
        if WINCH_PENDING.swap(false, Ordering::SeqCst) && pty_open {
            sync_winsize(pty_fd);
        }
        let sig = TERM_SIGNAL.swap(0, Ordering::SeqCst);
        if sig != 0 && !child_exited {
            unsafe {
                libc::kill(child_pid, sig);
            }
        }

        if !child_exited {
            let w = unsafe { libc::waitpid(child_pid, &mut child_status, libc::WNOHANG) };
            if w == child_pid {
                child_exited = true;
                pin_stream = None;
                reading_prompt = false;
                reading_pin = false;
                pin_buf.clear();
            }
        }

        let mut pfds = Vec::with_capacity(4);
        let idx_stdin = stdin_open.then(|| {
            let i = pfds.len();
            pfds.push(libc::pollfd {
                fd: libc::STDIN_FILENO,
                events: libc::POLLIN,
                revents: 0,
            });
            i
        });
        let idx_pty = pty_open.then(|| {
            let i = pfds.len();
            pfds.push(libc::pollfd {
                fd: pty_fd,
                events: libc::POLLIN,
                revents: 0,
            });
            i
        });
        let idx_listen = pin_stream.is_none().then(|| {
            let i = pfds.len();
            pfds.push(libc::pollfd {
                fd: listen_fd,
                events: libc::POLLIN,
                revents: 0,
            });
            i
        });
        let idx_pin = (pin_stream.is_some() && reading_prompt).then(|| {
            let i = pfds.len();
            pfds.push(libc::pollfd {
                fd: pin_stream.as_ref().unwrap().as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            });
            i
        });

        let rc = unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, 50) };
        if rc < 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        if rc == 0 {
            continue;
        }

        if let Some(i) = idx_listen {
            if pfds[i].revents & libc::POLLIN != 0 {
                if let Ok((stream, _)) = listener.accept() {
                    if peer_same_uid(&stream) {
                        let _ = stream.set_nonblocking(true);
                        pin_stream = Some(stream);
                        reading_prompt = true;
                        reading_pin = false;
                        prompt_buf.clear();
                    }
                }
            }
        }

        if let Some(i) = idx_pin {
            if pfds[i].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                let mut tmp = [0u8; 512];
                let res = pin_stream.as_mut().unwrap().read(&mut tmp);
                match res {
                    Ok(n) if n > 0 => {
                        let avail = (MAX_PROMPT + 2).saturating_sub(prompt_buf.len());
                        prompt_buf.extend_from_slice(&tmp[..n.min(avail)]);
                        if prompt_buf.contains(&b'\n') || prompt_buf.len() >= MAX_PROMPT + 2 {
                            let end = prompt_buf
                                .iter()
                                .position(|&b| b == b'\n')
                                .unwrap_or(prompt_buf.len());
                            let line = &prompt_buf[..end];
                            reading_prompt = false;
                            if line.first() == Some(&b'N') {
                                // Display SSH_ASKPASS_PROMPT=none touch notices without entering
                                // PIN mode so touch-only and noalwaysUv keys stay clear.
                                let msg = String::from_utf8_lossy(&line[1..]);
                                let _ = write_all_fd(libc::STDOUT_FILENO, b"\r\n");
                                let _ = write_all_fd(libc::STDOUT_FILENO, msg.as_bytes());
                                let _ = write_all_fd(libc::STDOUT_FILENO, b"\r\n");
                                pin_stream = None;
                                reading_pin = false;
                            } else {
                                let msg_bytes = if line.first() == Some(&b'P') {
                                    &line[1..]
                                } else {
                                    line
                                };
                                let msg = String::from_utf8_lossy(msg_bytes);
                                reading_pin = true;
                                pin_buf.clear();
                                show_prompt(&msg);
                            }
                        }
                    }
                    Err(e)
                        if matches!(
                            e.kind(),
                            io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                        ) => {}
                    _ => {
                        pin_stream = None;
                        reading_prompt = false;
                        reading_pin = false;
                    }
                }
            }
        }

        if let Some(i) = idx_pty {
            if pfds[i].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                let mut buf = [0u8; 8192];
                let n = unsafe { libc::read(pty_fd, buf.as_mut_ptr().cast(), buf.len()) };
                if n > 0 {
                    let slice = &buf[..n as usize];
                    if reading_pin {
                        let avail = OUT_BUF_CAP.saturating_sub(out_buf.len());
                        out_buf.extend_from_slice(&slice[..slice.len().min(avail)]);
                    } else {
                        let _ = write_all_fd(libc::STDOUT_FILENO, slice);
                    }
                } else if n == 0 {
                    pty_open = false;
                } else {
                    let kind = io::Error::last_os_error().kind();
                    if !matches!(kind, io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted) {
                        pty_open = false;
                    }
                }
            }
        }

        if let Some(i) = idx_stdin {
            if pfds[i].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                let mut buf = Zeroizing::new([0u8; 1024]);
                let n =
                    unsafe { libc::read(libc::STDIN_FILENO, buf.as_mut_ptr().cast(), buf.len()) };
                if n > 0 {
                    let slice = &buf[..n as usize];
                    if reading_pin {
                        for &ch in slice {
                            match ch {
                                b'\r' | b'\n' => {
                                    if let Some(mut s) = pin_stream.take() {
                                        let mut reply =
                                            Zeroizing::new(Vec::with_capacity(pin_buf.len() + 2));
                                        reply.push(b'P');
                                        reply.extend_from_slice(&pin_buf);
                                        reply.push(b'\n');
                                        let _ = s.write_all(&reply);
                                        let _ = s.flush();
                                    }
                                    pin_buf.clear();
                                    reading_pin = false;
                                    let _ = write_all_fd(libc::STDOUT_FILENO, b"\r\n");
                                    flush_out(&mut out_buf);
                                    break;
                                }
                                0x03 | 0x04 => {
                                    if let Some(mut s) = pin_stream.take() {
                                        let _ = s.write_all(b"C\n");
                                        let _ = s.flush();
                                    }
                                    pin_buf.clear();
                                    reading_pin = false;
                                    let _ = write_all_fd(libc::STDOUT_FILENO, b"\r\n");
                                    flush_out(&mut out_buf);
                                    break;
                                }
                                0x7f | 0x08 => {
                                    pin_buf.pop();
                                }
                                c if (0x20..0x7f).contains(&c) && pin_buf.len() < MAX_PIN => {
                                    pin_buf.push(c);
                                }
                                _ => {}
                            }
                        }
                    } else if pty_open {
                        let _ = write_all_fd(pty_fd, slice);
                    }
                } else if n == 0 {
                    stdin_open = false;
                } else {
                    let kind = io::Error::last_os_error().kind();
                    if !matches!(kind, io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted) {
                        stdin_open = false;
                    }
                }
            }
        }
    }

    flush_out(&mut out_buf);
    drop(pty_master);

    if !child_exited {
        unsafe {
            libc::waitpid(child_pid, &mut child_status, 0);
        }
    }

    drop(tios);
    if libc::WIFEXITED(child_status) {
        Ok(libc::WEXITSTATUS(child_status))
    } else if libc::WIFSIGNALED(child_status) {
        Ok(128 + libc::WTERMSIG(child_status))
    } else {
        Ok(1)
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let argv0 = args
        .first()
        .and_then(|s| Path::new(s).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");

    if argv0 == "ssh-pin-askpass" {
        std::process::exit(run_askpass(args.get(1).map(String::as_str)));
    }
    if args.get(1).map(String::as_str) == Some("--askpass") {
        std::process::exit(run_askpass(args.get(2).map(String::as_str)));
    }
    if args.len() < 2 {
        eprintln!("usage: ssh-pin-mux <command> [args...]");
        std::process::exit(64);
    }

    match run_mux(&args[1..]) {
        Ok(code) => std::process::exit(code),
        Err(e) => {
            eprintln!("ssh-pin-mux: {e}");
            std::process::exit(1);
        }
    }
}
