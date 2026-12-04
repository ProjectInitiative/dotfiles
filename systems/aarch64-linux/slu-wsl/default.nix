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
