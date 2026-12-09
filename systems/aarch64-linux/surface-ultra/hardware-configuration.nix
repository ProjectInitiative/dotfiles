# Hardware configuration for surface-ultra.
#
# Target: SanDisk 4 TB NVMe; Linux root is LUKS2 -> Bcachefs on p6, with the
# Linux-owned ESP on p5. UUIDs were read from the prepared target disk. Keep
# Windows p1-p4 untouched; GRUB writes only to the Linux ESP mounted at /boot.
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot = {
    initrd = {
      # NVMe + xhci needed to find root; USB keyboard may need xhci_hid modules.
      availableKernelModules = [
        "xhci_pci"
        "nvme"
        "usb_storage"
        "sd_mod"
        "usbhid"
      ];
      kernelModules = [ "bcachefs" ];
      systemd = {
        enable = true;
        fido2.enable = true;
      };
      luks.devices."slu-root" = {
        device = "/dev/disk/by-uuid/b4f60827-7450-4356-8035-8eee36aef711";
        crypttabExtraOpts = [ "fido2-device=auto" ];
      };
    };

    kernelModules = [ "bcachefs" ];
    supportedFilesystems = [ "bcachefs" ];

    loader = {
      # GRUB (NOT systemd-boot, NOT Limine) — enforced/overridden by the SLU
      # hardware module; kept here for documentation.
      grub.enable = true;
      efi.canTouchEfiVariables = false; # Project Mu NVRAM writes unreliable
    };
  };

  fileSystems = {
    # Mount the Bcachefs top-level once; home, nix, and void are subvolumes
    # within this tree, not separate block-device mounts.
    "/" = {
      device = "/dev/mapper/slu-root";
      fsType = "bcachefs";
    };
    # Linux-owned ESP only; leave the cloned Windows ESP untouched.
    "/boot" = {
      device = "/dev/disk/by-uuid/6E24-FDD2";
      fsType = "vfat";
      options = [ "umask=0077" ];
    };
  };

  swapDevices = [ ];

  # Enables DHCP on each ethernet and wireless interface.
  networking.useDHCP = lib.mkDefault true;
  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
}
