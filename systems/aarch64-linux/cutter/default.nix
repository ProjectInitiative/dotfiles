{
  config,
  pkgs,
  inputs,
  namespace,
  lib,
  modulesPath,
  ...
}:

with lib;
with lib.${namespace};

let
  # Plain cross-compiled aarch64 kernel from nixpkgs (no Rockchip patches).
  # AVF applies its own 6.1 patches via boot.kernelPatches.
  crossKernel =
    inputs.nixpkgs.legacyPackages.x86_64-linux.pkgsCross.aarch64-multiplatform.linuxPackages_6_1;

  cfg = config.${namespace};
in
{
  imports = [
    inputs.nixos-avf.nixosModules.avfInitial
    inputs.nixos-avf.nixosModules.avf
  ];

  # The AVF module handles:
  # - Kernel (linuxPackages_6_1 with patches — cross-compiled below on x86_64)
  # - Bootloader (systemd-boot)
  # - FileSystems (/, /boot, /mnt/internal, /mnt/shared)
  # - Networking (systemd-networkd, avahi, ttyd)
  avf.defaultUser = "kylepzak";

  # Native kernel by default (auto-emulated on x86_64); pure x86_64 -> aarch64
  # cross-compile via .#cutter-cross.
  boot.kernelPackages = lib.mkOverride 40 pkgs.linuxPackages_6_1;

  # koiTerminal (unlike upstream GrapheneOS Terminal) only materializes the
  # "android" virtiofs share (from /storage/emulated); the "internal" share
  # ($APP_DATA_DIR/files) is dropped by ConfigJson.SharedPathJson. Without
  # nofail the guest drops to emergency mode on the failed /mnt/internal
  # mount. Matches outlawsanzhang/nixos-avf-koiTerminal.
  fileSystems."/mnt/internal".options = [ "nofail" ];
  fileSystems."/mnt/shared".options = [ "nofail" ];

  # koiTerminal's serial console keyboard requires console_in in vm_config.json
  # (ConfigJson maps a missing key to false -> setVmConsoleInputSupported(false),
  # leaving the ttyS0 console read-only). The koiTerminal nixos-avf fork sets
  # this; upstream nix-community does not.
  avf.vmConfig.console_in = true;

  # nixpkgs 6.1 stable (>= 6.1.18x) already contains the upstream removal of
  # __virtio_clear_bit(vdev, VIRTIO_F_ACCESS_PLATFORM) in virtballoon_validate,
  # so the AOSP android-16.0.0_r2 arm64-balloon.patch series fails with
  # "previously applied" on that hunk. Use a sanitized copy with that one
  # hunk dropped; everything else is unchanged. If another AVF hunk gets
  # backported to 6.1.y, regenerate: fetch
  # android-16.0.0_r2 build/debian/kernel/patches/avf/arm64-balloon.patch,
  # drop the offending hunk, update this file.
  boot.kernelPatches = lib.mkForce [
    {
      name = "avf";
      patch = ./patches/arm64-balloon-6.1.189.patch;
      structuredExtraConfig = with lib.kernel; {
        SND_VIRTIO = module;
        SND = yes;
        SOUND = yes;
      };
    }
  ];

  projectinitiative = {
    kernel.crossPackages = crossKernel;

    settings = {
      stateVersion = "25.05";
    };

    system = {
      nix-config = enabled;
    };

    suites = {
      loft = {
        enable = true;
        enableClient = true;
        enableServer = true;
      };
      development = enabled;
    };
  };

  # Enable OpenSSH for remote access
  services.openssh.enable = true;
}
