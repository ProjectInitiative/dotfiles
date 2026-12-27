# fex — x86_64/i686 emulation on aarch64 via FEX (binfmt_misc)
#
# Fast x86 emulation for ARM hosts (Surface Laptop Ultra, DGX Spark cluster).
# Registers FEXInterpreter with binfmt_misc for x86_64 + i686 ELF binaries
# and (optionally) lets the Nix daemon build x86 derivations inside the
# sandbox through FEX.
#
# DEFAULT OFF — enable per-host (systems/aarch64-linux/surface-ultra) once
# the bare-metal install is real. When enabled, packages that are skipped on
# aarch64 (x86-only AppImage wrappers like bambu-studio) can run via
# emulation instead of being dropped — see modules/home/suites/
# digital-creation/default.nix for the guarded-incompatible pattern.
{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
with lib;
let
  cfg = config.${namespace}.hardware.fex;

  fexPkg = pkgs.fex.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      # When binfmt_misc launches fexwrap instead of FEXInterpreter directly,
      # AT_EXECFD is consumed by the wrapper and /proc/sys/fs/binfmt_misc is
      # absent inside the Nix sandbox. Without this, QueryInterpreterInstalled()
      # returns false, causing FEX's ExecveHandler to re-exec /proc/self/exe
      # directly — bypassing fexwrap and overwriting argv[0] (which breaks
      # every makeCWrapper --inherit-argv0 tool such as python3.withPackages).
      substituteInPlace Source/Tools/FEXInterpreter/FEXInterpreter.cpp \
        --replace-fail \
          'const bool InterpreterInstalled = QueryInterpreterInstalled(ExecutedWithFD, PortableInfo);' \
          'const bool InterpreterInstalled = QueryInterpreterInstalled(ExecutedWithFD || getenv("FEX_EXECVEFD") != nullptr, PortableInfo);' \
        --replace-fail \
          '  if (ExecutedWithFD) {' \
          "  if (ExecutedWithFD || (FEXFD != -1 && Program.ProgramPath.starts_with('/'))) {"
    '';
  });

  # FEX cannot run Go binaries as-is: Go's SIGURG-based async preemption
  # corrupts guest state under FEX's signal emulation (upstream FEX-Emu/FEX
  # issues #4131 "race condition with deferred signal handling" and #5810
  # "Async signal ucontext RIP rewrite corrupts guest state", both still open
  # as of FEX 2612). Setting GODEBUG=asyncpreemptoff=1 works around it.
  #
  # binfmt_misc needs a real binary as the interpreter (a shell script fails
  # with ENOEXEC), so this is a tiny aarch64 wrapper that sets the variable
  # and execs FEX. The kernel hands the interpreter
  #   argv = [interp, binary, original_argv0, args...]
  # (the duplicate is what the P flag adds); FEX wants
  #   argv = [FEXInterpreter, binary, args...].
  fexWrapper = pkgs.runCommand "fex-binfmt-wrapper" {
    nativeBuildInputs = [ pkgs.stdenv.cc ];
  } ''
    mkdir -p $out/bin
    cat > fexwrap.c <<'EOF'
    #define _GNU_SOURCE
    #include <unistd.h>
    #include <stdlib.h>
    #include <string.h>
    #include <fcntl.h>
    #include <stdio.h>
    #include <limits.h>
    #include <glob.h>

    /* nixpkgs python envs (python3.withPackages) rely on argv[0] to locate their
       site-packages: the env's bin/python3 is a makeBinaryWrapper that execs the
       base python. FEX's guest execve resets argv[0] to the binary path, so
       sys.prefix ends up as the base python and elftools & co. are not found
       (breaks auto-patchelf). Hand the interpreter NIX_PYTHONPATH directly. */
    static void maybe_python_env(const char *binary) {
        const char *bin = strstr(binary, "/bin/");
        if (!bin) return;
        if (strncmp(bin + 5, "python", 6) != 0) return;
        size_t len = (size_t)(bin - binary);
        char prefix[PATH_MAX];
        if (len == 0 || len >= sizeof prefix) return;
        memcpy(prefix, binary, len);
        prefix[len] = '\0';
        char pat[PATH_MAX];
        snprintf(pat, sizeof pat, "%s/lib/python3.*/site-packages", prefix);
        glob_t g;
        if (glob(pat, 0, NULL, &g) == 0 && g.gl_pathc > 0) {
            /* Do not overwrite: when makeCWrapper execs base python3.13, the
               wrapper invocation already set NIX_PYTHONPATH for the -env. */
            setenv("NIX_PYTHONPATH", g.gl_pathv[0], 0);
        }
        globfree(&g);
    }

    int main(int argc, char **argv) {
        setenv("GODEBUG", "asyncpreemptoff=1", 1);
        /* V8/Node (npm ci) dies in a nondeterministic CHECK failure under FEX's
           half-barrier TSO emulation; the full barriers are correct. */
        setenv("FEX_HalfBarrierTSOEnabled", "0", 1);

        /* Inside Nix sandboxes (and env -i), HOME=/homeless-shelter does not
           exist, so FEX's GetHomeDirectory() falls back to PWD (or ".") and
           creates .config/fex-emu and .local/share/fex-emu right inside the
           build directory — breaking Linux kconfig with ".config: Is a
           directory" and polluting working trees. Redirect FEX's own state
           dirs without altering HOME or XDG_* for guest programs. */
        const char *home = getenv("HOME");
        if (!home || !*home || access(home, W_OK) != 0) {
            setenv("FEX_APP_CONFIG_LOCATION", "/tmp/fex-emu/config/", 0);
            setenv("FEX_APP_DATA_LOCATION", "/tmp/fex-emu/data/", 0);
            setenv("FEX_APP_CACHE_LOCATION", "/tmp/fex-emu/cache/", 0);
        }

        /* binfmt_misc with the P flag hands us [interp, binary, original_argv0,
           args...]. FEX only erases the extra argv entry when it was started
           with an exec fd (binfmt_misc's O flag), which is what makes the guest
           see original_argv0 as argv[0]. Pass the fd explicitly so nixpkgs'
           python-env wrappers resolve sys.prefix correctly. */
        if (argc > 1) {
            maybe_python_env(argv[1]);
            int fd = open(argv[1], O_RDONLY);
            if (fd >= 0) {
                char fdbuf[16];
                snprintf(fdbuf, sizeof fdbuf, "%d", fd);
                setenv("FEX_EXECVEFD", fdbuf, 1);
                setenv("FEX_EXECVEFD_PATH", argv[1], 1);
            }
        }

        char **nargv = calloc(argc + 2, sizeof(char *));
        int j = 0;
        nargv[j++] = "${fexPkg}/bin/FEXInterpreter";
        for (int i = 1; i < argc; i++) nargv[j++] = argv[i];
        nargv[j] = NULL;
        execv("${fexPkg}/bin/FEXInterpreter", nargv);
        return 127;
    }
    EOF
    $CC -O2 -o $out/bin/fexwrap fexwrap.c
  '';
in
{
  options.${namespace}.hardware.fex = {
    enable = mkEnableOption "FEX x86_64/i686 emulation via binfmt_misc";

    enableNixCrossBuilds = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Allow the Nix daemon to build x86_64-linux/i686-linux derivations
        using FEX inside the sandbox (extra-platforms + sandbox paths).
        Performance depends heavily on FEX's JIT; leave off unless needed.
      '';
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [ fexPkg ];

    # 1. Register FEX with binfmt_misc for x86_64 and i686
    boot.binfmt.registrations = {
      FEX-x86_64 = {
        interpreter = "${fexWrapper}/bin/fexwrap";
        # ELF magic must cover all 16 e_ident bytes: 4 (\x7fELF) + 3
        # (class/data/version) + 9 padding, then e_type (\x02\x00) at
        # offset 16 and e_machine (\x3e\x00) at 18. An earlier version of
        # this registration only had 8 padding bytes, which shifted
        # e_type/e_machine one byte early so the mask never matched and
        # every x86_64 exec failed with ENOEXEC.
        magicOrExtension = "\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00";
        mask = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\xfe\\xff\\xff\\xff";
        offset = 0;
        matchCredentials = true;
        fixBinary = true;
        preserveArgvZero = true;
        wrapInterpreterInShell = false;
      };

      # Upstream FEXInterpreter checks /proc/sys/fs/binfmt_misc/FEX-x86 (not FEX-i686).
      FEX-x86 = {
        interpreter = "${fexWrapper}/bin/fexwrap";
        magicOrExtension = "\\x7fELF\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x03\\x00";
        mask = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\xfe\\xff\\xff\\xff";
        offset = 0;
        matchCredentials = true;
        fixBinary = true;
        preserveArgvZero = true;
        wrapInterpreterInShell = false;
      };
    };

    # 2. Allow the Nix daemon to build x86 derivations using FEX inside the sandbox
    nix.settings = mkIf cfg.enableNixCrossBuilds {
      extra-platforms = [
        "x86_64-linux"
        "i686-linux"
      ];
      extra-sandbox-paths = [
        "/run/binfmt"
        "${fexPkg}"
      ];
    };
  };
}
