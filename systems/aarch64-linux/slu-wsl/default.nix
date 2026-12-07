# slu-wsl — Surface Laptop Ultra WSL guest (aarch64 NixOS-WSL)
#
# Plain NixOS inside WSL2 on the Surface Laptop Ultra. NOT the SLU bare-metal
# host (that's `surface-ultra` with the nixos-on-arm hardware stack) — this is
# a standard dev-tool estate node used to build/test arm64 host-level builds
# on real arm hardware (native aarch64 nix builds, no binfmt/cross).
#
# Bootstrap (first switch onto this flake, from inside the guest):
#   sudo nixos-rebuild switch --flake .#slu-wsl
# See the provisioning notes at the bottom for the sops seeding step that
# must happen BEFORE the first build (encrypted module eval-time decrypt).
{
  config,
  pkgs,
  inputs,
  namespace,
  lib,
  ...
}:
with lib;
with lib.${namespace};
{
  imports = [
    # NixOS-WSL base module: provides the wsl.* options, virtual /boot and
    # fileSystems wiring, and disables the bare-metal bootloader assertions.
    inputs.nixos-wsl.nixosModules.default
  ];

  networking.hostName = "slu-wsl";

  # ── NixOS-WSL ────────────────────────────────────────────────────────────
  # wsl.tarballInputPath left default: the upstream makeTarball/init (from the
  # original nixos@nixos.taildeab2.ts.net provisioning) is only needed when
  # converting a distro tarball; this guest already runs NixOS-WSL.
  wsl = {
    enable = true;
    defaultUser = "kylepzak";
    # Windows interop (PATH sharing, /init binfmt) — defaults are fine.
  };

  services.tailscale.enable = true;

  # ── tailscale0 MTU clamp (WSL2-only workaround) ─────────────────────────
  # SSH over Tailscale (and any traffic with packets near the interface MTU)
  # hangs at the OpenSSH key exchange ("expecting SSH2_MSG_KEX_ECDH_REPLY")
  # because oversized packets are silently dropped. This guest runs Tailscale
  # natively INSIDE WSL2 while the Windows host also runs Tailscale, so peer
  # traffic is double-encapsulated (WireGuard-in-WSL-NAT-in-WireGuard): the
  # effective path MTU is well below tailscale0's default 1280 (eth0 is 1360).
  # With DF (fragmentation off), IPv4 probes at 1228+ bytes lose 100% of
  # packets; ≤1178 bytes are fine. Clamping tailscale0 to 1200 (TCP MSS
  # ~1148) fixes SSH over Tailscale without touching the SSH KEX algorithms.
  # Not conclusive: the exact nesting path was never packet-traced from the
  # Windows side, so if the Windows Tailscale is ever removed this can be
  # deleted. Note MTU 1200 < 1280 also breaks IPv6-over-tailscale0 (IPv6
  # minimum MTU is 1280); this workaround is for IPv4 tailnet traffic.
  # Implementation notes:
  #   - networking.interfaces.tailscale0.* is NOT used: the scripted
  #     networking brings interfaces up itself and would race/conflict with
  #     tailscaled creating the device. The upstream tailscale module
  #     (services.tailscale) exposes no MTU option, so a oneshot is the
  #     supported mechanism here.
  #   - bindsTo/partOf tailscaled.service: tailscaled re-creates tailscale0
  #     with its default MTU on every restart, so this unit re-runs with it.
  #   - ExecStart waits up to 30s for the interface (bounded), then applies
  #     the MTU with Nix-managed iproute2.
  systemd.services.tailscale-mtu = {
    description = "Clamp tailscale0 MTU to 1200 (WSL2 nested-Tailscale MTU workaround)";
    wantedBy = [
      "multi-user.target"
      "tailscaled.service"
    ];
    bindsTo = [ "tailscaled.service" ];
    partOf = [ "tailscaled.service" ];
    after = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Hard bound at the unit level on top of the script's 30s loop.
      TimeoutStartSec = "40s";
    };
    script = ''
      for _ in $(seq 1 30); do
        if ${pkgs.iproute2}/bin/ip link show tailscale0 >/dev/null 2>&1; then
          ${pkgs.iproute2}/bin/ip link set dev tailscale0 mtu 1200
          echo "tailscale0 MTU set to 1200"
          exit 0
        fi
        sleep 1
      done
      echo "tailscale0 did not appear within 30s; MTU not applied" >&2
      exit 1
    '';
  };

  # ── Standard estate user + dev tooling ──────────────────────────────────
  # The common-module user auto-creates kylepzak with the hashed password
  # from sops + authorized keys from the ssh-pub-keys input. WSL guest user
  # must match wsl.defaultUser so the import lands in an existing account.
  ${namespace} = {
    user = {
      enable = true;
      extraGroups = [ "wheel" ];
    };

    settings = {
      stateVersion = "26.05";
    };

    system = {
      nix-config = enabled;
    };

    suites = {
      development = enabled;
    };

    # x86_64 emulation via FEX (rationale in the comment block above): the
    # WSL interop binfmt only routes PE/MZ to Windows Prism, so Nix needs
    # Linux-side emulation to build cache-miss x86 derivations (sops-nix
    # hooks) when deploying x86 hosts (capstan1) from this guest.
    hardware.fex = {
      enable = true;
      enableNixCrossBuilds = true;
    };

    # networking = {
    #   tailscale = {
    #     enable = true;
    #     # WSL: kubectl and other Go resolvers read /etc/resolv.conf directly,
    #     # bypassing systemd-resolved's per-link split DNS — tailscaled must own
    #     # the file so MagicDNS names (main-cluster-proxy.taildeab2.ts.net) work.
    #     acceptDns = true;
    #   };
    # };
  };

  home-manager = {
    backupFileExtension = "backup";
    users.kylepzak.${namespace} = {
      suites = {
        development.enable = true;
      };
    };
  };

  # ── x86_64 emulation (FEX) ────────────────────────────────────────────
  # Windows Prism does NOT help here: the WSL interop binfmt entry only
  # routes PE/MZ binaries to Windows (verified: x86_64 Linux ELF exec gives
  # "Exec format error"), so Nix cannot build x86_64-linux derivations on
  # this aarch64 guest. Needed to build (small, cache-miss) x86 derivations
  # like sops-nix decrypt-sops/parse-yaml-or-json when deploying x86 hosts
  # (capstan1) via deploy-rs from this machine. FEX binfmt module ported
  # from the dotfiles-slu worktree (DEC-0064); enableNixCrossBuilds adds
  # nix extra-platforms + sandbox paths so the daemon builds x86 derivations
  # through FEX inside the sandbox. FEX 2604 verified standalone: x86_64
  # hello runs without a rootfs.

  # ── binfmt registration, WSL-style ─────────────────────────────────────
  # systemd-binfmt is disabled on this guest: WSL >=3.x kernel-protects the
  # mini_init-registered WSLInterop entry from distro-side deregistration
  # (EACCES even for root), so the WSL-generated /run/systemd/generator
  # drop-in that deletes + re-registers WSLInterop as an ExecStartPost of
  # systemd-binfmt fails on every start, failing the unit and every
  # nixos-rebuild switch. Disabling the unit means that drop-in never runs,
  # WSLInterop survives untouched, and the (off-by-one-corrected, see the
  # fex module) FEX registrations are applied by our own oneshot instead.
  # The binfmt_misc filesystem itself is mounted by WSL's mini_init before
  # systemd starts; the automount After + bounded wait is belt-and-braces.
  # The nixos-wsl warning about wsl.interop.register is advisory: without
  # systemd-binfmt running there is no apply-flush that could remove
  # WSLInterop, so no re-registration is needed.
  systemd.services.systemd-binfmt.enable = lib.mkForce false;

  systemd.services.fex-binfmt-register = {
    description = "Register FEX x86_64/i686 binfmt_misc entries";
    wantedBy = [ "multi-user.target" ];
    after = [ "proc-sys-fs-binfmt_misc.automount" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script =
      let
        # Canonical nixpkgs binfmt-magics.nix patterns (see the fex module for
        # the off-by-one story: nine NULs between EI_VERSION and e_type).
        fexLines = [
          ":FEX-x86_64:M:0:\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:${pkgs.fex}/bin/FEXInterpreter:PCF"
          ":FEX-i686:M:0:\\x7fELF\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x06\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:${pkgs.fex}/bin/FEXInterpreter:PCF"
        ];
      in
      ''
        BFM=/proc/sys/fs/binfmt_misc
        for _ in $(seq 1 10); do
          [ -e "$BFM/register" ] && break
          sleep 1
        done
        [ -e "$BFM/register" ] || { echo "binfmt_misc not mounted" >&2; exit 1; }
        ${lib.concatMapStringsSep "\n" (line: ''
          name=''${line%%:*}
          if [ -e "$BFM/$name" ]; then
            echo "$name already registered"
          else
            printf "%s\n" "${line}" > "$BFM/register"
          fi
        '') fexLines}
      '';
  };

  # ── SSH ──────────────────────────────────────────────────────────────────
  # Reachable over tailscale (and localhost:22 via WSL port forwarding).
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  environment.systemPackages = with pkgs; [
    git
  ];

  # ── GPU passthrough for Docker (tessera dev on arm64 WSL) ────────────────
  # The Windows host driver lives in /usr/lib/wsl/lib (dxg + CUDA/NVML libs);
  # nixos-wsl symlinks it into hardware.graphics.extraPackages. CDI generation
  # must use the wsl discovery mode (no kernel nvidia module on WSL) and needs
  # LD_LIBRARY_PATH set to find libdxcore.so, since /usr/lib/wsl/lib is not in
  # the default loader path for the systemd service. systemd sets it via
  # nvidia-container-toolkit-cdi-generator.serviceEnvironment.
  hardware.nvidia-container-toolkit = {
    enable = true;
    discovery-mode = "wsl";
    suppressNvidiaDriverAssertion = true;
    mount-nvidia-docker-1-directories = false;
  };
  # The nvidia-container-toolkit module unconditionally mounts Linux-kernel
  # driver files (hardware.nvidia.package lib dir, driverLink /run/opengl-driver
  # and mount-nvidia-executables binaries) into every GPU container. On WSL
  # those kernel-module libs are dead weight and — worse — the CUDA image's
  # LD_LIBRARY_PATH (/usr/local/nvidia/lib) picks the kernel-driver NVML up
  # FIRST, before the working /usr/lib/wsl dxg-based libs, and NVML fails
  # with "Unknown Error". Point the package at an empty tree and drop the
  # executables so the CDI spec carries only the WSL driver mounts.
  hardware.nvidia.package = pkgs.runCommand "nvidia-wsl-empty" { } "mkdir -p $out";
  hardware.nvidia-container-toolkit.mount-nvidia-executables = false;
  # The module disables the create-symlinks hook by default; re-enable it so
  # the CDI spec symlinks the WSL driver's nvidia-smi into /usr/bin (CUDA
  # base images ship no nvidia-smi binary of their own).
  hardware.nvidia-container-toolkit.enable-hooks = [ "create-symlinks" ];
  systemd.services.nvidia-container-toolkit-cdi-generator.serviceConfig.Environment = [
    "LD_LIBRARY_PATH=/usr/lib/wsl/lib"
  ];

  # ── User id collision with the provisioning user ────────────────────────
  # The guest was provisioned with wsl.defaultUser = "nixos" (uid 1000). The
  # estate user module pins kylepzak to uid 1000 → useradd would collide at
  # switch time. Shift kylepzak to 1001 on this host; the provisioning user
  # stays usable for rescue access.
  users.users.kylepzak.uid = lib.mkForce 1001;

  # ── WSL 2.9.8+ mount-guard unit fix ──────────────────────────────────
  # WSL's init generates /run/systemd/generator/wsl-mnt-guard.service with
  # ExecStart=/bin/true — but NixOS-WSL's minimal /bin has no `true`, so the
  # unit fails 203/EXEC and every nixos-rebuild switch exits 4 (switch-to-
  # configuration restarts sysinit-reactivation.target, which starts it once
  # /mnt/wsl is mounted). NixOS-WSL#1100; no upstream release fixes it yet
  # (2605.7.2 is newest). Drop-in: swap in a real no-op. ExecStop=/bin/mount
  # is fine — /bin/mount exists.
  systemd.services."wsl-mnt-guard" = {
    overrideStrategy = "asDropin";
    serviceConfig.ExecStart = [ "" "${pkgs.coreutils}/bin/true" ];
  };

  # WSL guests have no bootloader/disk layout of their own — NixOS-WSL
  # provides the virtual / boot wiring. No disko, no systemd-boot here.
  system.stateVersion = "26.05";
}
