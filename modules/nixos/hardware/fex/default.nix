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
        interpreter = "${fexPkg}/bin/FEXInterpreter";
        magicOrExtension = "\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00";
        mask = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff";
        offset = 0;
        matchCredentials = true;
        fixBinary = true;
        preserveArgvZero = true;
        wrapInterpreterInShell = false;
      };

      FEX-i686 = {
        interpreter = "${fexPkg}/bin/FEXInterpreter";
        magicOrExtension = "\\x7fELF\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x06\\x00";
        mask = "\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff";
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
