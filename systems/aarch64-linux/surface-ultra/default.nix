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
let
  refindMinimalTheme = pkgs.fetchFromGitHub {
    owner = "evanpurkhiser";
    repo = "rEFInd-minimal";
    rev = "a3f573b361a7e8f55be606d38bc011b08d02e5e0";
    hash = "sha256-ALDa8bhgiHyIRmyGh8/1P56TvEG/gqC0qOqAWbtURyg=";
  };
  refindFont = pkgs.runCommand "refind-dark-assets" {
    nativeBuildInputs = [
      pkgs.imagemagick
    ];
  } ''
    mkdir -p "$out"
    convert -size 64x64 xc:'#141820' "$out/bg-dark.png"
    convert -size 288x288 xc:none -fill '#2e3848' -draw 'roundrectangle 0,0 287,287 28,28' "$out/sel-big.png"
    convert -size 112x112 xc:none -fill '#2e3848' -draw 'roundrectangle 0,0 111,111 18,18' "$out/sel-small.png"
    convert ${refindMinimalTheme}/icons/os_nixos.png -channel RGB -negate +channel "$out/os_nixos_light.png"
    convert ${refindMinimalTheme}/icons/os_linux.png -channel RGB -negate +channel "$out/os_linux_light.png"
  '';
in
{
  imports = [
    # Real p5/p6 UUIDs, LUKS2/FIDO2 unlock, Bcachefs root, and Linux ESP.
    ./hardware-configuration.nix

    # All SLU kernel patches, out-of-tree modules, daemons, quirks, services.
    inputs.nixos-on-arm.nixosModules.surface-laptop-ultra
  ];

  # Keep systemd-boot on Linux p5 as the underlying entry generator AND as the
  # #2 UEFI NVRAM fallback behind rEFInd. Keep Windows on its own p1 ESP and
  # use the firmware boot menu (Volume Down) for Windows.
  boot.loader.systemd-boot = {
    enable = true;
    configurationLimit = 10;
    consoleMode = "auto";
  };
  boot.loader.grub.enable = false;

  # Hide Stage 1/2 console text and fbcon rolling-shutter transitions without
  # breaking GNOME Shell cursor/dialogs (unlike nvidia_drm.fbdev=0 which left
  # simpledrm attached). Press Esc during boot to toggle verbose logs.
  boot.plymouth = {
    enable = true;
    theme = "bgrt";
  };
  boot.consoleLogLevel = 1;
  boot.initrd.verbose = false;

  # Install rEFInd + rEFInd-minimal theme onto /boot/EFI/refind and sync
  # menuentries from systemd-boot's /boot/loader/entries/*.conf so NixOS
  # generations and 00-known-good stay automatic and systemd-boot stays as a
  # working fallback both inside rEFInd and in UEFI BootOrder.
  system.activationScripts.installRefind = {
    deps = [ "specialfs" ];
    text = ''
      ${config.systemd.services.sync-refind.serviceConfig.ExecStart} || echo "warning: installRefind failed; systemd-boot remains intact" >&2
    '';
  };

  systemd.paths.sync-refind = {
    description = "Watch /boot/loader/entries for NixOS generation updates";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "/boot/loader/entries";
  };

  systemd.services.sync-refind = {
    description = "Sync rEFInd menuentries from systemd-boot entries";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/boot/loader/entries";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "sync-refind-conf" ''
      set -euo pipefail
      if ! ${pkgs.util-linux}/bin/mountpoint -q /boot; then
        exit 0
      fi

      REFIND_DIR="/boot/EFI/refind"
      mkdir -p "$REFIND_DIR/themes/rEFInd-minimal" "$REFIND_DIR/fonts" "$REFIND_DIR/icons"

      cp -f ${pkgs.refind}/share/refind/refind_aa64.efi "$REFIND_DIR/refind_aa64.efi"
      cp -rf ${pkgs.refind}/share/refind/icons/. "$REFIND_DIR/icons/"
      cp -rf ${refindMinimalTheme}/. "$REFIND_DIR/themes/rEFInd-minimal/"
      cp -f ${pkgs.refind}/share/refind/fonts/liberation-mono-regular-24.png "$REFIND_DIR/fonts/liberation-mono-regular-24.png"
      cp -f ${refindFont}/bg-dark.png "$REFIND_DIR/themes/rEFInd-minimal/bg-dark.png"
      cp -f ${refindFont}/sel-big.png "$REFIND_DIR/themes/rEFInd-minimal/sel-big.png"
      cp -f ${refindFont}/sel-small.png "$REFIND_DIR/themes/rEFInd-minimal/sel-small.png"
      cp -f ${refindFont}/os_nixos_light.png "$REFIND_DIR/themes/rEFInd-minimal/icons/os_nixos_light.png"
      cp -f ${refindFont}/os_linux_light.png "$REFIND_DIR/themes/rEFInd-minimal/icons/os_linux_light.png"

      ${pkgs.python3}/bin/python3 - <<'PY'
import glob
import os
import re

entries_dir = "/boot/loader/entries"
out_path = "/boot/EFI/refind/refind.conf"

def parse_entry(path):
    data = {}
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(None, 1)
            if len(parts) == 2:
                data[parts[0]] = parts[1]
    return data

gen_entries = []
known_good = None
for path in glob.glob(os.path.join(entries_dir, "*.conf")):
    base = os.path.basename(path)
    if base == "00-known-good.conf":
        known_good = path
    else:
        m = re.search(r"nixos-generation-(\d+)", base)
        if m:
            gen_entries.append((int(m.group(1)), path))

gen_entries.sort(key=lambda x: -x[0])

lines = [
    "# Managed by NixOS (surface-ultra installRefind activation script)",
    "timeout 5",
    "use_graphics_for linux",
    "scanfor manual",
    "default_selection 1",
    "",
    "# Dark theme with visible labels scaled for 3270x2180",
    "hideui singleuser,arrows,badges",
    "icons_dir themes/rEFInd-minimal/icons",
    "banner themes/rEFInd-minimal/bg-dark.png",
    "banner_scale fillscreen",
    "selection_big themes/rEFInd-minimal/sel-big.png",
    "selection_small themes/rEFInd-minimal/sel-small.png",
    "showtools shutdown,reboot",
    "big_icon_size 256",
    "small_icon_size 96",
    "font fonts/liberation-mono-regular-24.png",
    "",
]

def emit_entry(title, path):
    e = parse_entry(path)
    if "linux" not in e:
        return
    title = title.replace('"', "'")
    lines.append(f'menuentry "{title}" {{')
    lines.append("    icon /EFI/refind/themes/rEFInd-minimal/icons/os_nixos_light.png")
    lines.append(f'    loader {e["linux"]}')
    if "initrd" in e:
        lines.append(f'    initrd {e["initrd"]}')
    if "options" in e:
        lines.append(f'    options "{e["options"]}"')
    lines.append("}")
    lines.append("")

if len(gen_entries) >= 1:
    gen_num, path = gen_entries[0]
    emit_entry(f"NixOS Current (Gen {gen_num})", path)
if len(gen_entries) >= 2:
    gen_num, path = gen_entries[1]
    emit_entry(f"NixOS Previous (Gen {gen_num})", path)
if known_good:
    emit_entry("NixOS Known Good", known_good)

if os.path.exists("/boot/EFI/systemd/systemd-bootaa64.efi"):
    lines.extend([
        'menuentry "systemd-boot (All Gens / Fallback)" {',
        "    icon /EFI/refind/themes/rEFInd-minimal/icons/os_linux_light.png",
        "    loader /EFI/systemd/systemd-bootaa64.efi",
        "}",
        "",
    ])

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines))
PY

      # Ensure rEFInd Boot Manager is first in UEFI BootOrder while keeping
      # Linux Boot Manager (systemd-boot) right behind it as #2 fallback.
      BOOT_SRC="$(${pkgs.util-linux}/bin/findmnt -n -o SOURCE /boot || true)"
      if [ -n "$BOOT_SRC" ] && [ -e "$BOOT_SRC" ]; then
        PART_NUM="$(${pkgs.util-linux}/bin/lsblk -no PARTN "$BOOT_SRC" 2>/dev/null | head -n1 || true)"
        PKNAME="$(${pkgs.util-linux}/bin/lsblk -no PKNAME "$BOOT_SRC" 2>/dev/null | head -n1 || true)"
        if [ -n "$PART_NUM" ] && [ -n "$PKNAME" ] && [ -e "/dev/$PKNAME" ]; then
          EFIVAR_OUT="$(${pkgs.efibootmgr}/bin/efibootmgr 2>/dev/null || true)"
          REFIND_NUM="$(echo "$EFIVAR_OUT" | ${pkgs.gnugrep}/bin/grep -i "rEFInd Boot Manager" | ${pkgs.gnused}/bin/sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' | head -n1 || true)"
          if [ -z "$REFIND_NUM" ]; then
            ${pkgs.efibootmgr}/bin/efibootmgr -c -d "/dev/$PKNAME" -p "$PART_NUM" -L "rEFInd Boot Manager" -l '\EFI\refind\refind_aa64.efi' >/dev/null 2>&1 || true
            EFIVAR_OUT="$(${pkgs.efibootmgr}/bin/efibootmgr 2>/dev/null || true)"
            REFIND_NUM="$(echo "$EFIVAR_OUT" | ${pkgs.gnugrep}/bin/grep -i "rEFInd Boot Manager" | ${pkgs.gnused}/bin/sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' | head -n1 || true)"
          fi
          CUR_ORDER="$(echo "$EFIVAR_OUT" | ${pkgs.gnused}/bin/sed -n 's/^BootOrder: //p' | head -n1 || true)"
          if [ -n "$REFIND_NUM" ] && [ -n "$CUR_ORDER" ]; then
            NEW_ORDER="$REFIND_NUM"
            for id in $(echo "$CUR_ORDER" | tr ',' ' '); do
              if [ "$id" != "$REFIND_NUM" ]; then
                NEW_ORDER="$NEW_ORDER,$id"
              fi
            done
            if [ "$NEW_ORDER" != "$CUR_ORDER" ]; then
              ${pkgs.efibootmgr}/bin/efibootmgr -o "$NEW_ORDER" >/dev/null 2>&1 || true
            fi
          fi
        fi
      fi
    '';
    };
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

  # Power off automatically if the LUKS prompt sits untouched for 5 minutes
  # (prevents battery drain after an unattended firmware/SoC reset).
  boot.initrd.systemd.timers."slu-luks-poweroff" = {
    wantedBy = [ "initrd.target" ];
    conflicts = [ "cryptsetup.target" ];
    timerConfig = {
      OnActiveSec = "5min";
      Unit = "slu-luks-poweroff.service";
    };
  };
  boot.initrd.systemd.services."slu-luks-poweroff" = {
    unitConfig.ConditionPathExists = "!/dev/mapper/slu-root";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl poweroff --no-block";
    };
  };

  # Keep Stage 1 quiet behind Plymouth ("Esc" reveals logs) while preserving
  # pm_debug_messages in dmesg/journalctl for s2idle wake IRQ attribution.
  boot.kernelParams = [
    "quiet"
    "loglevel=1"
    "udev.log_level=3"
    "rd.systemd.show_status=auto"
    "pm_debug_messages"
  ];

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

    # Flap debug service disabled now that suspend loop is resolved.
    enableFlapDebug = false;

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

    # Decrypted at build time from sensitive/slu-rt1320.enc.yaml and mapped
    # to bare-metal DMI filenames for rt1320-sdw.ko DSP FW + RAE tuning.
    rt1320Firmware = pkgs.runCommand "slu-rt1320-firmware"
      {
        nativeBuildInputs = [ pkgs.sops pkgs.coreutils ];
        SOPS_AGE_KEY_FILE = config.sops.secrets.sensitive_not_secret_age_key.path;
      }
      ''
        dir="$out/lib/firmware/realtek/rt1320"
        mkdir -p "$dir"
        base="Microsoft_Microsoft_Surface_Laptop_Ultra_2115"
        sops -d --extract '["rt1320_Microsoft_Virtual_None.dat"]' ${../../../sensitive/slu-rt1320.enc.yaml} \
          | tr -d '"' | base64 -d > "$dir/rt1320_$base.dat"
        sops -d --extract '["rt1320_RAE_Microsoft_Virtual_None_0.dat"]' ${../../../sensitive/slu-rt1320.enc.yaml} \
          | tr -d '"' | base64 -d > "$dir/rt1320_RAE_$base""_0.dat"
        sops -d --extract '["rt1320_RAE_Microsoft_Virtual_None_2.dat"]' ${../../../sensitive/slu-rt1320.enc.yaml} \
          | tr -d '"' | base64 -d > "$dir/rt1320_RAE_$base""_2.dat"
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

    # Emulate x86_64/i686 Linux binaries and allow x86_64 Nix builds via FEX binfmt_misc
    hardware.fex = {
      enable = true;
      enableNixCrossBuilds = true;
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

  # Hardware-specific PipeWire EQ / Bass Enhancer / Multiband Compressor for
  # tuning SLU's RT1320 speakers without affecting other hosts.
  home-manager.users.kylepzak.services.easyeffects.enable = true;

  # Clean top-level bcachefs snapshots into /snapshots/{home,void} (avoids
  # putting .bcachefs_automated_snapshots inside /home/kylepzak or /void).
  systemd.services.slu-bcachefs-snapshot = {
    description = "Create and prune read-only bcachefs snapshots in /snapshots";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "slu-bcachefs-snapshot" ''
        set -euo pipefail
        BCH="${pkgs.bcachefs-tools}/bin/bcachefs"
        STAMP="$(date +%Y-%m-%d_%H-%M-%S)"

        snapshot_and_prune() {
          local src="$1"
          local dst_dir="$2"
          local keep=24
          [ -d "$src" ] || return 0
          mkdir -p "$dst_dir"
          if [ ! -e "$dst_dir/$STAMP" ]; then
            "$BCH" subvolume snapshot -r "$src" "$dst_dir/$STAMP"
          fi
          # Keep the newest $keep snapshots; delete older ones
          mapfile -t snaps < <(ls -1 "$dst_dir" | sort -r)
          if [ "''${#snaps[@]}" -gt "$keep" ]; then
            for old in "''${snaps[@]:$keep}"; do
              "$BCH" subvolume delete "$dst_dir/$old" || true
            done
          fi
        }

        snapshot_and_prune /home/kylepzak /snapshots/home
        snapshot_and_prune /void /snapshots/void
      '';
    };
  };

  systemd.timers.slu-bcachefs-snapshot = {
    description = "Hourly bcachefs snapshots for /home/kylepzak and /void";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };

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
