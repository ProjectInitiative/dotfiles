# Hardware configuration for surface-ultra.
#
# Target: SanDisk 4 TB NVMe; Linux root is LUKS2 -> Bcachefs on p6, with the
# Linux-owned ESP on p5. UUIDs were read from the prepared target disk. Keep
# Windows p1-p4 untouched; systemd-boot writes only to Linux ESP mounted at /boot.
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
        # Built-in keyboard/trackpad/touchscreen (MSHW0794/MSHW0734/MSHW0735)
        # at the LUKS prompt. The MT8901 controllers they hang off (pinctrl,
        # GPIO/EINT, I2C, SSPM) are built-in (=y) and ship in the kernel image;
        # these two are modules and must be listed for the initrd.
        "i2c_hid_acpi"
        "hid_multitouch"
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
      # systemd-boot writes only to the Linux-owned p5 ESP mounted at /boot.
      efi.canTouchEfiVariables = false; # Set boot order manually in firmware.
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
