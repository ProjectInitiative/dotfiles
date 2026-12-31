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

    # Visage IR face auth (vd55g1 exposes standard V4L2 GREY on /dev/video1).
    inputs.visage.nixosModules.default
  ];

  # Keep systemd-boot on Linux p5 as the underlying entry generator AND as the
  # #2 UEFI NVRAM fallback behind rEFInd. Keep Windows on its own p1 ESP and
  # use the firmware boot menu (Volume Down) for Windows.
  boot.loader.systemd-boot = {
    enable = true;
    # Arm64 uncompressed Image (63M) + dual initrds (base + passphrase = 76M)
    # = up to 139M/gen on a 1 GiB ESP; 5 gens + 100M known-good leaves headroom.
    configurationLimit = 5;
    consoleMode = "auto";
  };
  boot.loader.grub.enable = false;

  # ------------------------------------------------------------------
  # TPM: NTC0702:00 (Nuvoton firmware TPM) enumerates via ACPI, but
  # tpm_crb_acpi times out on cmdReady / TPM_LOC_STATE_x.Relinquish (-62
  # ETIME), so /dev/tpm{0,rm0} never appear. Upstream tpm2.target stalls
  # 90 s waiting on them, so mask the target and disable the built-in
  # crb_acpi_driver_init probe (CONFIG_TCG_CRB=y) for now.
  # TODO: debug Nuvoton NTC0702:00 cmdReady timeout and re-enable TPM2.
  # ------------------------------------------------------------------
  systemd.units."tpm2.target".enable = false;
  boot.initrd.systemd.units."tpm2.target".enable = false;

  # Load USB4 / Thunderbolt host controller modules in stage 1 so a docked
  # keyboard/mouse (e.g. ThinkPad TB4 dock USB3 tunnel) works at the LUKS
  # prompt. Requires nixos-on-arm 0057 (omarchy 1082: retry N1x host DP IN
  # adapters after stage-1 DPRX teardown) + 0058 (omarchy 1086).
  boot.initrd.kernelModules = [
    "thunderbolt"
    "thunderbolt_platform"
  ];
  boot.initrd.availableKernelModules = [
    "hid_logitech_dj"
    "hid_logitech_hidpp"
  ];

  # Light the keyboard backlight (level 3 via HID output report [0xD5, 0x03]
  # on MSHW0794 / 045E:0CC7) during stage 1 so keys are readable at the LUKS
  # passphrase prompt. Uses pure shell matching (no grep in minimal initrd).
  boot.initrd.systemd.services.surface-kbd-backlight-init = {
    description = "Enable keyboard backlight (level 3) for LUKS prompt";
    wantedBy = [ "cryptsetup-pre.target" "initrd.target" ];
    before = [ "systemd-ask-password-console.service" "cryptsetup.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        for ue in /sys/class/hidraw/hidraw*/device/uevent; do
          [ -r "$ue" ] || continue
          while IFS= read -r line; do
            case "$line" in
              HID_ID=*:0000045E:00000CC7|HID_ID=*:0000045e:00000cc7)
                tmp="''${ue%/device/uevent}"
                dev="/dev/''${tmp##*/}"
                if [ -c "$dev" ]; then
                  printf '\325\003' > "$dev" || true
                  exit 0
                fi
                ;;
            esac
          done < "$ue"
        done
        sleep 0.5
      done
      exit 0
    '';
  };

  # Keep pm_debug_messages in dmesg/journalctl for s2idle wake IRQ attribution;
  # enable PCIe ASPM powersupersave (~1.1 W awake idle saving measured) and
  # eDP Panel Replay (nvidia-open 0015 v5; DPCD 0x1B0 full-panel post-modeset).
  boot.kernelParams = lib.mkMerge [
    [
      "pm_debug_messages"
      "pcie_aspm.policy=powersupersave"
      "cpuidle.governor=teo"
      # Disable built-in tpm_crb_acpi probe (-62 timeout) until TPM2 debugged.
      "initcall_blacklist=crb_acpi_driver_init"
      # Requires 0015-edp-psr-panel-replay.patch (v7: dynamic debounced 2s
      # post-modeset Panel Replay on internal eDP gated off while external
      # displays are active, EVO-synced exit with DPCD 0x2022 wait) + 0017
      # (defer MST/display events off NVKMS thread).
      "nvidia_modeset.enable_panel_replay=1"
    ]
    (lib.mkAfter [ "loglevel=4" ])
  ];

  # Keep lockup/RCU/oops diagnostics usable (without forcing panic while
  # efi_pstore/ramoops is unreliable on Project Mu).
  boot.kernel.sysctl = {
    "kernel.sysrq" = 244;
    "kernel.softlockup_all_cpu_backtrace" = 1;
    "kernel.hardlockup_all_cpu_backtrace" = 1;
    "kernel.hung_task_timeout_secs" = 60;
  };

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

  # Upstream power-profiles-daemon orders itself After=multi-user.target and
  # display-manager.target (and systemd cannot clear After= in a drop-in), so
  # slow oneshots (n1x-rt1320-stereo) delay it past gnome-shell's D-Bus timeout
  # at login. Patch the unit directly so it starts before GNOME.
  services.power-profiles-daemon.package = pkgs.power-profiles-daemon.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      sed -i 's/^After=.*/After=dbus.socket basic.target/' $out/lib/systemd/system/power-profiles-daemon.service
    '';
  });

  # Lid-close behavior is controlled dynamically via the Insomnia Quick Settings
  # toggle (off = normal suspend on AC & battery; on = stay awake & lock/blank).
  #
  # Note: temporary AC/battery slu-usb4-power-mode udev rule removed 2026-12-28
  # because waking NVDA8100:0[0-2] from runtime suspend with a USB4 dock attached
  # permanently wedges the host router for the boot (-ETIMEDOUT on config space).
  # Re-enabling the ~1.3 W battery saving requires a proper USB4 wake/reset path.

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

    # Disable automatic ALS backlight scaling (manual brightness keys only).
    useAutoBacklight = false;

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
    # 7200 s (2 h) matches ikegam/surface-ultra-misc's verified default (19.3 h /
    # 9 cycles); 28800 s (8 h) sat too close to the ~9-10 h N1X DRIPS reset
    # cliff (omacom/omarchy-pkgs#5964).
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
      boot-polish = {
        enable = true;
        luksPoweroff.enable = true;
        secureBoot.enable = true;
      };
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
      "3d-printing" = enabled;
    };
  };

  home-manager = {
    backupFileExtension = "backup";
    users.kylepzak.${namespace} = {
      # On-demand local Hyperflare endpoint (~/local-llm). Keyless localhost only.
      cli-apps.omp.models.providers.local-flare = {
        baseUrl = "http://127.0.0.1:8000/v1";
        api = "openai-completions";
        auth = "none";
        discovery.type = "openai-models-list";
      };
      suites = {
        development.enable = true;
        "3d-printing" = {
          enable = true;
          # NVIDIA proprietary GL + Wayland: route OrcaSlicer through Mesa/zink
          # and disable WebKit DMA-BUF rendering (matches nixpkgs'
          # withNvidiaGLWorkaround without forcing a source rebuild).
          orcaSlicer.nvidiaGLWorkaround = true;
          # Native aarch64 OrcaSlicer + tools. Bambu Studio stays opt-in
          # (toggle bambuStudio.enable if the native source build is wanted).
          bambuStudio.enable = false;
        };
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
  # Expose the N1X Blackwell GPU to Docker & Podman via CDI (/var/run/cdi)
  # for local inference (Hyperflare / TensorFold / vLLM).
  hardware.nvidia-container-toolkit.enable = true;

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
    pkgs.${namespace}.hyperflare
    minicom
    usbutils
    android-tools

    alsa-utils
    pavucontrol

    yubikey-manager
    yubioath-flutter

    # Full ArtCraft suite from the artcraft-nix flake (pinned-source builds,
    # latest releases). Mirrors what the ArtCraft Launcher would install —
    # every catalog app — packaged natively instead of via the launcher.
    # wordcraft-cli / gridcraft-cli build the offline recovery doc in
    # docs/offline-recovery. Add via
    # inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.<name>
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.cadcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.figcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.texturecraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.photocraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.filmcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.soundcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.solidcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.pdfcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.wordcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.deckcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.gridcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.vectorcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.designcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.effectcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.lightcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.materialcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.anicraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.fontcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.craft-anything
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.stencilcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.loopcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.boxcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.mailcraft
    inputs.artcraft.packages.${pkgs.stdenv.hostPlatform.system}.notecraft

    # Camera diagnostics (SLU webcam is libcamera/PipeWire based)
    libcamera
    v4l-utils
  ];

  # Visage IR face auth (lock screen only so GDM stays password-only and
  # unlocks GNOME Keyring once at login without a second prompt).
  # Work around visage's hardcoded x86_64 onnxruntime prebuilt on aarch64.
  services.visage =
    let
      ortAarch64 = pkgs.stdenvNoCC.mkDerivation {
        pname = "onnxruntime-static-for-ort-sys";
        version = "1.23.2";
        src = pkgs.fetchurl {
          url = "https://cdn.pyke.io/0/pyke:ort-rs/ms@1.23.2/aarch64-unknown-linux-gnu.tar.lzma2";
          hash = "sha256-wlJIwy2E8ii51YS4SzHhV35IENRr614wTp+jQMAAF2w=";
        };
        dontUnpack = true;
        nativeBuildInputs = [ pkgs.xz ];
        installPhase = ''
          mkdir -p "$out/lib"
          xz --format=raw --lzma2=dict=64MiB -dc "$src" | tar xf - -C "$out/lib"
          test -f "$out/lib/libonnxruntime.a"
          ln -s "$out/lib/libonnxruntime.a" "$out/libonnxruntime.a"
        '';
      };
    in
    {
      enable = true;
      package = inputs.visage.packages.${pkgs.stdenv.hostPlatform.system}.visage.overrideAttrs (_: {
        ORT_LIB_LOCATION = ortAarch64;
      });
      camera = "/dev/video1";
      pam.enable = true;
      pam.timeoutSeconds = 6;
      liveness.enable = false;
    };

  # Skip startup warmup frames so visage-resume.service doesn't flash the IR LED on wake.
  systemd.services.visaged.environment.VISAGE_WARMUP_FRAMES = "0";

  security.pam.services = {
    gdm-password.enableGnomeKeyring = true;
    gnome-shell.rules.auth.visage = {
      order = 900;
      control = "[success=done default=ignore]";
      modulePath = "${config.services.visage.package}/lib/security/pam_visage.so";
      settings.timeout = 6;
    };
  };

  # Fingerprint reader: TODO(hardware) — identify the device on first boot
  # (likely Goodix I2C); enable services.fprintd once known.

  services.fwupd.enable = true;
  services.printing.enable = true;

  # Unified-memory (GB20B) allocations from CUDA/ML are system RAM and are not
  # counted against cgroup memory limits; a runaway job can panic the kernel
  # instead of triggering the OOM killer. earlyoom kills it early.
  services.earlyoom.enable = true;

  # YubiKey: pcscd exposes the CCID applets (OATH/PIV/OpenPGP) to
  # ykman + Yubico Authenticator; the udev rules give the logged-in
  # user uaccess to the FIDO/OTP hidraw nodes.
  services.pcscd.enable = true;
  services.udev.packages = with pkgs; [ yubikey-personalization ];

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
  home-manager.users.kylepzak = {
    services.easyeffects.enable = true;
    # Stop/start cleanly with PipeWire so surface-ultra-amp-sleep stopping
    # PipeWire on suspend fallback doesn't trigger SIGABRT crash loops.
    systemd.user.services.easyeffects = {
      Unit = {
        BindsTo = [ "pipewire.service" ];
        PartOf = [ "pipewire.service" ];
        After = [ "pipewire.service" ];
      };
      Install.WantedBy = [ "pipewire.service" ];
    };
  };

  # Clean top-level bcachefs snapshots into /snapshots/{home,void} (avoids
  # putting .bcachefs_automated_snapshots inside /home/kylepzak or /void).
  systemd.services.slu-bcachefs-snapshot = {
    description = "Create and prune read-only bcachefs snapshots in /snapshots";
    serviceConfig = {
      Type = "oneshot";
      IOSchedulingClass = "idle";
      IOWeight = 10;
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
      Persistent = false;
      RandomizedDelaySec = "10m";
    };
  };

  # Zero-overhead s2idle power/DRIPS logger: records one line before entering
  # sleep and one line on wake so overnight sleeps can be analyzed after the fact.
  environment.etc."systemd/system-sleep/slu-sleep-log" = {
    mode = "0755";
    text = ''
      #!${pkgs.bash}/bin/bash
      phase="''${1:-}"
      kind="''${2:-}"
      LOG=/var/log/slu-sleep.log
      read_opt() { [ -r "$1" ] && cat "$1" || echo ""; }
      ts="$(${pkgs.coreutils}/bin/date +%s)"
      iso="$(${pkgs.coreutils}/bin/date -Is)"
      en="$(read_opt /sys/class/power_supply/BAT1/energy_now)"
      st="$(read_opt /sys/class/power_supply/BAT1/status)"
      ok="$(read_opt /sys/power/suspend_stats/success)"
      ht="$(read_opt /sys/power/suspend_stats/total_hw_sleep)"
      hl="$(read_opt /sys/power/suspend_stats/last_hw_sleep)"
      irq="$(read_opt /sys/power/pm_wakeup_irq)"
      printf '%s %s %s %s energy=%s status=%s success=%s hw_total=%s hw_last=%s irq=%s\n' \
        "$iso" "$ts" "$phase" "$kind" "$en" "$st" "$ok" "$ht" "$hl" "$irq" >> "$LOG"
    '';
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
