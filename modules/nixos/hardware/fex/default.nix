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

  fexPkg = pkgs.fex;

  # Emulation engine selection. FEX is a fast JIT but (as of FEX 2604/2612)
  # it corrupts Go runtime binaries: random SIGSEGVs with garbage pointers
  # ("unexpected fault address", nil derefs in unrelated packages). Root
  # cause (verified 2026-12-08 on slu-wsl): Go's asynchronous preemption -
  # SIGURG delivered into JIT code plus ucontext register patching - is a
  # FEX weak spot. GODEBUG=asyncpreemptoff=1 makes sops, go build, and the
  # go toolchain run flawlessly under FEX; no other knob (cpu.all=off,
  # GOGC=off, GOMAXPROCS=1, SMC/TSO options) helps. Inject it via
  # cfg.emulationEnv below. qemu-user remains the fallback for hosts where
  # that injection must not happen.
  #
  # Why a wrapper script instead of FEX's own config: FEX's runtime config
  # format is a FLAT {"Config":{"Name":"value"}} object (strarrays via
  # repeated keys) - NOT the sectioned "Options" template in Config.json.in,
  # which is docs/AOT-facing: using it as the runtime file parses cleanly
  # but silently applies nothing (verified on 2604+2612; the correct schema
  # does apply Env). Even with the right schema, a config-file channel is
  # fragile in the sandbox: the user layer resolves via GetHomeDirectory
  # (HOME=/homeless-shelter -> PWD fallback) and the global layer lives
  # inside the fex store path (workable via the overlay, but subtler).
  # Exporting in the binfmt interpreter is deterministic: binfmt execs the
  # wrapper AFTER the Nix sandbox scrubs the builder environment, and FEX
  # copies its own environment into the guest, so the vars reach every
  # emulated process.
  emulationWrapper = pkgs.writeShellScript "fex-binfmt-interpreter" (
    concatStringsSep "\n" (
      map (kv: "export ${kv}") cfg.emulationEnv
      ++ [ "exec ${fexPkg}/bin/FEX \"$@\"" ]
    )
  );

  # With a script interpreter the kernel's AT_EXECFD cannot survive the
  # shebang chain (second execve rebuilds the auxv), so FEX loads the guest
  # ELF by path - fine inside the sandbox (store is bind-mounted) - and the
  # P (preserve-argv[0]) flag must be dropped: without AT_EXECFD/AT_FLAGS,
  # FEX would mis-parse the extra kernel-inserted argv and shift guest
  # arguments by one. Non-P is the classic qemu-binfmt registration shape.
  # Empirically (live flag bisect on WSL kernel 6.18.58.1, 2026-12-08):
  # script interpreters register fine but exec returns ENOEXEC whenever the
  # O (open-binary) or C (credentials) flags are set; F (fix-binary) alone
  # works - the kernel pre-opens the script at registration and the shebang
  # chain runs. Raw-binary interpreters have no such constraint. So wrapper
  # mode registers with "F" only; matchCredentials is disabled in that mode.
  useWrapper = cfg.interpreter == "fex" && cfg.emulationEnv != [ ];

  interpreterX86_64 =
    if cfg.interpreter == "qemu-user" then "${pkgs.qemu-user}/bin/qemu-x86_64"
    else if useWrapper then "${emulationWrapper}"
    else "${fexPkg}/bin/FEXInterpreter";
  interpreterI686 =
    if cfg.interpreter == "qemu-user" then "${pkgs.qemu-user}/bin/qemu-i386"
    else if useWrapper then "${emulationWrapper}"
    else "${fexPkg}/bin/FEXInterpreter";

  flagsX86_64 = if useWrapper then "F" else "PCF";
  flagsI686 = if useWrapper then "F" else "PCF";

  # Canonical nixpkgs binfmt-magics.nix patterns (see the off-by-one note in
  # the registrations below). Escaped \xHH text: the kernel's scanarg +
  # string_unescape decode these; raw NUL bytes would be truncated by
  # string_unescape at the first NUL, silently producing a broad prefix
  # matcher instead (see the p10-bash incident in keel events 2026).
  magicX86_64 = "\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00";
  magicI686 = "\\x7fELF\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x06\\x00";
  maskElf = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff";

  # Registration lines for our own registration unit (used on WSL guests
  # where systemd-binfmt's WSL-generated ExecStartPost cannot succeed —
  # see systems/aarch64-linux/slu-wsl).
  binfmtLines = [
    ":FEX-x86_64:M:0:${magicX86_64}:${maskElf}:${interpreterX86_64}:${flagsX86_64}"
    ":FEX-i686:M:0:${magicI686}:${maskElf}:${interpreterI686}:${flagsI686}"
  ];
in
{
  options.${namespace}.hardware.fex = {
    enable = mkEnableOption "FEX x86_64/i686 emulation via binfmt_misc";

    interpreter = mkOption {
      type = types.enum [ "fex" "qemu-user" ];
      default = "fex";
      description = ''
        Which emulation engine the binfmt registrations point at. See the
        comment block above for the FEX-vs-qemu-user tradeoff (Go binaries
        crash under the FEX 2604 JIT).
      '';
    };

    emulationEnv = mkOption {
      type = with types; listOf str;
      default = [ ];
      example = [ "GODEBUG=asyncpreemptoff=1" ];
      description = ''
        Environment variables ("K=V") exported by the binfmt interpreter
        wrapper before exec'ing FEX, reaching every emulated process on
        this host - including Nix-sandboxed builds, whose scrubbed
        environment cannot carry them any other way. Only used with
        interpreter = "fex"; each entry turns into a shell export, so
        values must be shell-safe. Set to [ ] to register FEX directly
        without a wrapper (keeps the P preserve-argv[0] flag).
      '';
    };

    registerViaOwnUnit = mkEnableOption ''
      registering the binfmt entries from our own oneshot instead of
      systemd-binfmt. Required on NixOS-WSL: WSL >=3.x kernel-protects the
      mini_init-registered WSLInterop entry from distro-side deregistration
      (EACCES even for root), so systemd-binfmt's WSL-generated
      ExecStartPost (delete + re-register WSLInterop) always fails and fails
      the unit on every start. With this option the host should also disable
      systemd-binfmt (systemd.services.systemd-binfmt.enable = false) so the
      failing drop-in never runs; WSLInterop survives untouched either way.
    '';

    enableNixCrossBuilds = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Allow the Nix daemon to build x86_64-linux/i686-linux derivations
        through the emulated interpreter inside the sandbox
        (extra-platforms + sandbox paths).
      '';
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [ fexPkg ];

    # 1. Register FEX with binfmt_misc for x86_64 and i686
    #
    # N.B. The magic/mask strings below are the canonical values from
    # nixpkgs nixos/lib/binfmt-magics.nix (boot.binfmt.emulatedSystems uses
    # the same table). An earlier revision of this module had an off-by-one
    # in the magic/mask byte counts: the ELF64 header prefix needs NINE NUL
    # bytes between EI_VERSION and e_type (e_ident = 16 bytes: 4 magic +
    # class + data + version + OSABI + ABIVERSION + 7 padding), but the
    # strings carried eight. The shifted 19-byte pattern registers cleanly
    # and looks plausible in /proc/sys/fs/binfmt_misc, but can never match
    # (verified 2026-12-07 on slu-wsl: entry status displayed a plausible
    # pattern while kprobes showed load_misc_binary returning -ENOEXEC for
    # every x86_64 ELF). Symptom: "cannot execute binary file: Exec format
    # error" for all x86_64 binaries despite entries appearing healthy.
    # Verified fix: the corrected pattern runs x86_64 hello via FEX on
    # WSL2 kernel 6.18.58.1.
    boot.binfmt.registrations = {
      FEX-x86_64 = {
        interpreter = interpreterX86_64;
        magicOrExtension = magicX86_64;
        mask = maskElf;
        offset = 0;
        matchCredentials = !useWrapper;
        fixBinary = true;
        preserveArgvZero = !useWrapper;
        wrapInterpreterInShell = false;
      };

      FEX-i686 = {
        interpreter = interpreterI686;
        magicOrExtension = magicI686;
        mask = maskElf;
        offset = 0;
        matchCredentials = !useWrapper;
        fixBinary = true;
        preserveArgvZero = !useWrapper;
        wrapInterpreterInShell = false;
      };
    };

    # 3. Own registration unit (WSL guests, registerViaOwnUnit = true)
    systemd.services.fex-binfmt-register = mkIf cfg.registerViaOwnUnit {
      description = "Register FEX x86_64/i686 binfmt_misc entries";
      wantedBy = [ "multi-user.target" ];
      after = [ "proc-sys-fs-binfmt_misc.automount" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        BFM=/proc/sys/fs/binfmt_misc
        for _ in $(seq 1 10); do
          [ -e "$BFM/register" ] && break
          sleep 1
        done
        [ -e "$BFM/register" ] || { echo "binfmt_misc not mounted" >&2; exit 1; }
        # Always replace: the kernel registry persists across distro
        # restarts (only a full `wsl --shutdown` clears it), so a stale
        # entry pointing at a different interpreter must be re-registered.
        while IFS= read -r line; do
          # NB: register lines START with ':' (binfmt_misc format), so a plain
          # ''${line%%:*} would strip the whole string (empty name). Strip the
          # leading colon first, then take the name up to the next colon.
          name=''${line#:}
          name=''${name%%:*}
          echo -1 > "$BFM/$name" 2>/dev/null || true
          printf '%s\n' "$line" > "$BFM/register"
        done <<'LINES'
${lib.concatStringsSep "\n" binfmtLines}
LINES
      '';    };

    # 2. Allow the Nix daemon to build x86 derivations using FEX inside the sandbox
    nix.settings = mkIf cfg.enableNixCrossBuilds {
      extra-platforms = [
        "x86_64-linux"
        "i686-linux"
      ];
      extra-sandbox-paths = [
        "/run/binfmt"
        "${fexPkg}"
      ] ++ lib.optional useWrapper "${emulationWrapper}";
    };
  };
}
