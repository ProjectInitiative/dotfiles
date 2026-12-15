# surface-ultra — Microsoft Surface Laptop Ultra (NVIDIA RTX Spark N1X, aarch64)
#
# Functionally identical to thinkpad (daily-driver laptop, GNOME, dev suite)
# on the N1X SoC. All hardware enablement (kernel patches, out-of-tree
# modules, quirks, services) lives in nixos-on-arm:
#   inputs.nixos-on-arm.nixosModules.surface-laptop-ultra
# This host only sets the enablement options + host policy.
#
# Provisioning status: target disk laid out; core LUKS/Bcachefs config present.
# Remaining first-boot work:
#   - verify systemd-boot's removable fallback path and firmware boot selection
#   - secrets.enc.yaml: copy thinkpad's shape, re-encrypt for the new host key
#   - restic backup targets: decide destinations and retention
#   - camera firmware: extract nvCCU.img from the Windows partition, import
#     via sops, set cameraFirmware below
{
  lib,
  pkgs,
  inputs,
  namespace,
  config,
  ...
}:
with lib;
with lib.${namespace};
{
  imports = [
    # Real p5/p6 UUIDs, LUKS2/FIDO2 unlock, Bcachefs root, and Linux ESP.
    ./hardware-configuration.nix

    # All SLU kernel patches, out-of-tree modules, daemons, quirks, services.
    inputs.nixos-on-arm.nixosModules.surface-laptop-ultra
  ];

  # systemd-boot lives on Linux p5. Keep Windows on its own p1 ESP and use
  # the firmware boot menu for Windows; Project Mu NVRAM is not modified here.
  boot.loader.systemd-boot = {
    enable = true;
    configurationLimit = 10;
    # High-DPI panel: "max" still renders a tiny menu (native-res GOP, small
    # font). "keep" inherits the firmware's current mode — the firmware menu
    # is readable, so hand the same mode to systemd-boot. If still unreadable,
    # try a specific low numeric mode for upscaled text.
    consoleMode = "keep";
  };
  boot.loader.grub.enable = false;

  # Keep /boot/EFI/Microsoft synced from the Windows ESP (/dev/disk/by-label/SYSTEM)
  # whenever bootmgfw.efi or BCD changes, so systemd-boot auto-exposes Windows Boot Manager.
  systemd.services.sync-windows-bootmgfw = {
    description = "Sync Windows Boot Manager (EFI/Microsoft) to /boot if updated";
    wantedBy = [ "multi-user.target" ];
    after = [ "boot.mount" ];
    unitConfig.ConditionPathExists = "/dev/disk/by-label/SYSTEM";
    path = with pkgs; [ coreutils util-linux ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      mnt=$(mktemp -d)
      trap 'umount "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true' EXIT
      mount -o ro /dev/disk/by-label/SYSTEM "$mnt"
      src_efi="$mnt/EFI/Microsoft/Boot/bootmgfw.efi"
      dst_efi="/boot/EFI/Microsoft/Boot/bootmgfw.efi"
      [ -f "$src_efi" ] || exit 0
      if [ ! -f "$dst_efi" ] || [ "$(sha256sum "$src_efi" | cut -d' ' -f1)" != "$(sha256sum "$dst_efi" | cut -d' ' -f1)" ]; then
        cp -r "$mnt/EFI/Microsoft" /boot/EFI/
      fi
    '';
  };

  # ------------------------------------------------------------------
  # TPM: the SLU firmware exposes a TPM2 table for EFI (bootctl: "firmware
  # only, driver unavailable") but NO ACPI device ever enumerates — there is
  # no MSFT0101 node, so no TCG driver can bind and /dev/tpm{0,rm0} never
  # appear. Upstream tpm2.target unconditionally Wants those devices, so each
  # systemd pass (initrd + real root) stalls 90 s on the device-job timeout
  # (~3 min per boot). Override the target without the device sync in both;
  # re-enable the upstream unit once the firmware TPM becomes enumerable.
  # ------------------------------------------------------------------
  # The empty-assignment drop-in reset did NOT take effect at runtime
  # (dev-tpm0.device kept WantedBy=tpm2.target and the initrd unit never
  # deployed), so mask the target outright: nothing else depends on it, and
  # systemd skips masked units in Wants= chains without a timeout.
  systemd.units."tpm2.target".enable = false;
  boot.initrd.systemd.units."tpm2.target".enable = false;

  # Identify s2idle wake sources in every boot: the internal input EINTs
  # (fixed via udev) were followed by another short-cycle waker; this makes
  # the kernel log "PM: Triggering wakeup from IRQ N" for each suspend.
  boot.kernelParams = [ "pm_debug_messages" ];

  networking.hostName = "surface-ultra";

  # Firmware/EC writes the RTC as local time; Linux defaults to UTC, which
  # caused every boot to start ~6 h slow until NTP corrected (and produced
  # phantom 6 h gaps in journals / watchdog jumps).
  time.hardwareClockInLocalTime = true;

  # Boot must not block on network availability (offline use away from LAN).
  # NetworkManager-wait-online held the boot chain ~90 s waiting for DHCP
  # (it gated network-online.target, which loft.service / atuin sync want).
  # Mask it on this host only: the offline-tolerant services start
  # immediately and fail/retry until the network appears.
  systemd.services.NetworkManager-wait-online.enable = false;

  # ------------------------------------------------------------------
  # SLU hardware enablement (options defined in nixos-on-arm)
  # ------------------------------------------------------------------
  hardware.surface-laptop-ultra = {
    enable = true;

    # Experimental kernel-native MT8901 support (NVIDIA/Omarchy 001x series):
    # ACPI I2C controllers (NVDA0200), GPIO/EINT (NVDA9221) and SSPM — the
    # prerequisites for built-in keyboard/trackpad and the SSAM wake IRQ.
    # Build validated by patch-sequence check only; hardware validation pending.
    enableMt8901Platform = true;

    # Kernel-patch iteration through sccache (shared cache /var/cache/sccache,
    # visible to the Nix sandbox) — full rebuild ~9 min -> ~1 min per patch.
    enableSccache = true;

    # Temporary: flap evidence capture to /var/log/slu-flap.log
    enableFlapDebug = true;

    # Stock SSAM drivers + ikegam's out-of-tree helper modules (update-resilient;
    # nothing in-tree replaced).
    useSsamHelperModules = true;
    enableCamera = true;
    # Decrypted at build time from sensitive/slu-firmware.enc.yaml using the
    # host's /run/secrets/sensitive_not_secret_age_key (in extra-sandbox-paths).
    cameraFirmware = pkgs.runCommand "nvCCU.img"
      {
        nativeBuildInputs = [ pkgs.sops pkgs.coreutils ];
        SOPS_AGE_KEY_FILE = config.sops.secrets.sensitive_not_secret_age_key.path;
      }
      ''
        sops -d --extract '["camera_nvCCU_img_b64"]' ${../../../sensitive/slu-firmware.enc.yaml} \
          | tr -d '"' | base64 -d > "$out"
      '';

    enableThermald = true; # skin ≤ 45 °C; keep enabled until NVPCF 3.0 lands upstream
    enableTools = true;

    # Use the tested periodic GTDT wake workaround for long s2idle sessions.
    enableWakeTimer = true;
    wakeTimerPeriod = 7200;

    # Temporarily null to isolate whether nvme.quirks=15b7:5050:simple_suspend
    # prevented nvme0n1p6 from appearing in initrd.
    nvmeSuspendQuirk = null;
  };

  # ------------------------------------------------------------------
  # Desktop & suites (mirrors thinkpad)
  # ------------------------------------------------------------------
  ${namespace} = {
    settings = {
      stateVersion = "26.05";
    };

    encrypted.nix-signing = enabled;

    system = {
      displaylink.enable = false;
      nix-config = enabled;
    };

    gui = {
      gnome = enabled;
    };

    services = {
      power-profile-manager = enabled;
      # DISABLED: the SLU firmware exposes TPM nodes (/dev/tpm0, /dev/tpmrm0)
      # that systemd-tpm2-setup cannot initialize; each stalls to a timeout on
      # every boot. Re-enable only after the firmware TPM is validated.
      tpm = disabled;
    };

    suites = {
      loft = {
        enable = true;
        enableClient = true;
        enableServer = true;
      };
      attic = {
        enableClient = mkForce false;
      };
      development = enabled;
    };
  };

  home-manager = {
    backupFileExtension = "backup";
    users.kylepzak.${namespace} = {
      suites = {
        development.enable = true;
      };
    };
  };

  # ------------------------------------------------------------------
  # Networking / misc (mirrors thinkpad)
  # ------------------------------------------------------------------
  networking.networkmanager.enable = true;

  virtualisation = {
    docker.enable = true;
    spiceUSBRedirection.enable = true;
  };

  environment.systemPackages = with pkgs; [
    # Bcachefs administration, project-quota management, and chattr/lsattr.
    bcachefs-tools
    e2fsprogs
    quota

    smartmontools
    nvme-cli
    mtr
    vlc
    wireshark
    networkmanagerapplet
    minicom
    usbutils
    android-tools

    alsa-utils
    pavucontrol

    yubikey-manager
    yubioath-flutter

    # Camera diagnostics (SLU webcam is libcamera/PipeWire based)
    libcamera
    v4l-utils
  ];

  # Visage face auth: the SLU IR camera (VD55G1) is NOT a UVC node — it needs
  # the camera stack. TODO(hardware): evaluate visage-on-libcamera after the
  # camera firmware is in place; until then password/fingerprint only.

  # Fingerprint reader: TODO(hardware) — identify the device on first boot
  # (likely Goodix I2C); enable services.fprintd once known.

  services.fwupd.enable = true;
  services.printing.enable = true;

  users.users.kylepzak.extraGroups = [
    "tss"
    "adbusers"
    "dialout"
    "networkmanager"
  ];

  # ------------------------------------------------------------------
  # Audio (PipeWire, mirrors thinkpad; SLU UCM comes from nixos-on-arm module)
  # ------------------------------------------------------------------
  security.rtkit.enable = true;
  services.pipewire = {
    enable = mkForce true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # Disable the x11-bell module: its X11 error handler segfaults pipewire
    # whenever the Xwayland connection errors (SIGSEGV in
    # loop_destroy_source via x11_io_error_exit_handler — 6 coredumps today),
    # killing audio. The property gate turns the module load off entirely.
    extraConfig.pipewire."90-disable-x11-bell" = {
      "context.properties" = {
        "module.x11.bell" = false;
      };
    };
    wireplumber.extraConfig.bluetoothEnhancements = {
      "monitor.bluez.properties" = {
        "bluez5.codecs" = "[ sbc sbc_xq aac ldac aptx aptx_hd ]";
        "bluez5.enable-sbc-xq" = true;
        "bluez5.enable-msbc" = true;
        "bluez5.enable-hw-volume" = true;
        "bluez5.roles" = [
          "hsp_hs"
          "hsp_ag"
          "hfp_hf"
          "hfp_ag"
          "a2dp_sink"
          "a2dp_source"
        ];
      };
    };
  };
  services.pulseaudio.enable = false;
  hardware.alsa.enable = true;

  # MT7925 Wi-Fi/BT firmware (in linux-firmware; make sure it's included)
  hardware.firmware = [ pkgs.linux-firmware ];

  # Console key repeat uses the 500 ms workaround via the nixos-on-arm udev
  # rule; desktop-side (GNOME) repeat should also be set to delay 500 ms /
  # rate 40 — TODO(desktop): gsettings org.gnome.desktop.peripherals.keyboard

  # ------------------------------------------------------------------
  # TODO(hardware, first-boot checklist)
  # ------------------------------------------------------------------
  # 1. Generate hardware-configuration.nix from the real NVMe (Micron 4600).
  # 2. Verify `acpi_osi=!` took effect: USB/I2C/SPI alive (keyboard, touchpad).
  # 3. All SLU modules built against the booted kernel version (nix pins this).
  # 4. upower -d → BAT1 + ADP1 present (SSAM up).
  # 5. wpctl status → speakers, jack, mic array endpoints.
  # 6. brightnessctl -l → nvidia_0::lcd_backlight + surface::kbd_backlight.
  # 7. UNPLUG any USB4 dock before testing suspend (s2idle; untested upstream).
  # 8. nvidia-smi + glmark2-wayland sanity; check no vmap WARNs in dmesg.
}
