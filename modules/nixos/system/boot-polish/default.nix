# boot-polish — Shared high-DPI rEFInd + quiet Plymouth bgrt + LUKS idle poweroff
{
  lib,
  pkgs,
  config,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.system.boot-polish;
  isAarch64 = pkgs.stdenv.hostPlatform.isAarch64;
  refindEfi = if isAarch64 then "refind_aa64.efi" else "refind_x64.efi";
  systemdBootEfi = if isAarch64 then "systemd-bootaa64.efi" else "systemd-bootx64.efi";
  bootLoaderEfi = if (cfg.secureBoot.enable && isAarch64) then "shimaa64.efi" else refindEfi;
  luksNames = builtins.attrNames config.boot.initrd.luks.devices;
  defaultLuksDevice = if luksNames != [ ] then builtins.head luksNames else "root";

  # Microsoft-signed Debian arm64 shim + MokManager for UEFI presets that only
  # trust Microsoft & 3rd Party CA (e.g. Surface Project Mu without Custom keys).
  shimSignedDeb = pkgs.fetchurl {
    url = "https://deb.debian.org/debian/pool/main/s/shim-signed/shim-signed_1.51+16.1-2_arm64.deb";
    hash = "sha256-rYPatfAfVQNE5x3OKO+dUNAiUclmmYKMGJnG0oT1z1Q=";
  };

  shimHelpersDeb = pkgs.fetchurl {
    url = "https://deb.debian.org/debian/pool/main/s/shim-helpers-arm64-signed/shim-helpers-arm64-signed_1+16.1+2_arm64.deb";
    hash = "sha256-0eq0IIcf89X3zJODYnT2hz/Rlg2xcfbWIxsnb2jBzRo=";
  };

  shimAa64Pkg = pkgs.runCommand "shim-signed-aa64" {
    nativeBuildInputs = [ pkgs.dpkg ];
  } ''
    mkdir -p work "$out"
    dpkg-deb -x ${shimSignedDeb} work
    dpkg-deb -x ${shimHelpersDeb} work
    cp work/usr/lib/shim/shimaa64.efi.signed "$out/shimaa64.efi"
    cp work/usr/lib/shim/mmaa64.efi.signed "$out/mmaa64.efi"
    cp work/usr/lib/shim/fbaa64.efi.signed "$out/fbaa64.efi"
  '';

  # Patch IMAGE_DLLCHARACTERISTICS_NX_COMPAT (0x0100) into refind_aa64.efi so
  # Debian shim 16.1 accepts it under UEFI NX policy (refind sections are
  # already 4K-aligned with no W+X sections).
  refindEfiBin =
    if (cfg.secureBoot.enable && isAarch64) then
      pkgs.runCommand "refind-nxcompat" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        cp ${pkgs.refind}/share/refind/${refindEfi} "$out"
        chmod +w "$out"
        python3 - "$out" <<'PY'
        import struct, sys
        path = sys.argv[1]
        with open(path, "r+b") as f:
            data = bytearray(f.read())
            pe = struct.unpack_from("<I", data, 0x3c)[0]
            dll_off = pe + 24 + 70
            dll_chars, = struct.unpack_from("<H", data, dll_off)
            struct.pack_into("<H", data, dll_off, dll_chars | 0x0100)
            csum_off = pe + 24 + 64
            struct.pack_into("<I", data, csum_off, 0)
            if len(data) % 2:
                data.append(0)
            csum = 0
            for i in range(0, len(data), 2):
                csum += data[i] | (data[i + 1] << 8)
                csum = (csum & 0xffff) + (csum >> 16)
            csum = (csum & 0xffff) + (csum >> 16)
            csum += len(data)
            struct.pack_into("<I", data, csum_off, csum & 0xffffffff)
            f.seek(0)
            f.write(data)
        PY
      ''
    else
      "${pkgs.refind}/share/refind/${refindEfi}";

  refindMinimalTheme = pkgs.fetchFromGitHub {
    owner = "evanpurkhiser";
    repo = "rEFInd-minimal";
    rev = "a3f573b361a7e8f55be606d38bc011b08d02e5e0";
    hash = "sha256-ALDa8bhgiHyIRmyGh8/1P56TvEG/gqC0qOqAWbtURyg=";
  };

  refindDarkAssets = pkgs.runCommand "refind-dark-assets" {
    nativeBuildInputs = [ pkgs.imagemagick ];
  } ''
    mkdir -p "$out"
    convert -size 64x64 xc:'#141820' "$out/bg-dark.png"
    convert -size 288x288 xc:none -fill '#2e3848' -draw 'roundrectangle 0,0 287,287 28,28' "$out/sel-big.png"
    convert -size 112x112 xc:none -fill '#2e3848' -draw 'roundrectangle 0,0 111,111 18,18' "$out/sel-small.png"
    convert ${refindMinimalTheme}/icons/os_nixos.png -channel RGB -negate +channel "$out/os_nixos_light.png"
    convert ${refindMinimalTheme}/icons/os_linux.png -channel RGB -negate +channel "$out/os_linux_light.png"
  '';

  syncRefindConf = pkgs.writeShellScript "sync-refind-conf" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils ]}:$PATH"
    if ! ${pkgs.util-linux}/bin/mountpoint -q /boot; then
      exit 0
    fi

    REFIND_DIR="/boot/EFI/refind"
    mkdir -p "$REFIND_DIR/themes/rEFInd-minimal/icons" "$REFIND_DIR/fonts" "$REFIND_DIR/icons"

    install -m 0644 ${refindEfiBin} "$REFIND_DIR/${refindEfi}"
    cp -rf ${pkgs.refind}/share/refind/icons/. "$REFIND_DIR/icons/"
    cp -rf ${refindMinimalTheme}/. "$REFIND_DIR/themes/rEFInd-minimal/"
    cp -f ${pkgs.refind}/share/refind/fonts/liberation-mono-regular-24.png "$REFIND_DIR/fonts/liberation-mono-regular-24.png"
    cp -f ${refindDarkAssets}/bg-dark.png "$REFIND_DIR/themes/rEFInd-minimal/bg-dark.png"
    cp -f ${refindDarkAssets}/sel-big.png "$REFIND_DIR/themes/rEFInd-minimal/sel-big.png"
    cp -f ${refindDarkAssets}/sel-small.png "$REFIND_DIR/themes/rEFInd-minimal/sel-small.png"
    cp -f ${refindDarkAssets}/os_nixos_light.png "$REFIND_DIR/themes/rEFInd-minimal/icons/os_nixos_light.png"
    cp -f ${refindDarkAssets}/os_linux_light.png "$REFIND_DIR/themes/rEFInd-minimal/icons/os_linux_light.png"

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
        continue
    # Base generations are nixos-generation-<N>.conf; specialisations are
    # nixos-generation-<N>-specialisation-<name>.conf (thinkpad: safe,
    # capstan*/cargohold: core, cargohold: disable-rtcwake).
    m = re.match(r"nixos-generation-(\d+)(?:-specialisation-(.+?))?\.conf$", base)
    if m:
        gen_entries.append((int(m.group(1)), m.group(2), path))

# Group per generation: the base entry plus its named specialisations.
gens = {}
for gen, spec, path in gen_entries:
    g = gens.setdefault(gen, {"base": None, "specs": []})
    if spec is None:
        g["base"] = path
    elif spec != "passphrase":
        # Keep passphrase fallback in systemd-boot only so rEFInd stays clean.
        g["specs"].append((spec, path))
for g in gens.values():
    g["specs"].sort(key=lambda s: s[0])

order = sorted(gens, reverse=True)

def spec_label(spec):
    # safe -> Safe, core -> Core, disable-rtcwake -> Disable-rtcwake
    return spec[:1].upper() + spec[1:]

lines = [
    "# Managed by NixOS (boot-polish installRefind activation script)",
    "timeout 5",
    "use_graphics_for linux",
    "scanfor manual",
    "default_selection 1",
    "",
    "# Dark theme with visible labels scaled for high-DPI displays",
    "hideui singleuser,arrows,badges",
    "icons_dir themes/rEFInd-minimal/icons",
    "banner themes/rEFInd-minimal/bg-dark.png",
    "banner_scale fillscreen",
    "selection_big themes/rEFInd-minimal/sel-big.png",
    "selection_small themes/rEFInd-minimal/sel-small.png",
    "showtools shutdown,reboot",
    "big_icon_size ${if cfg.refind.hidpi then "256" else "128"}",
    "small_icon_size ${if cfg.refind.hidpi then "96" else "48"}",
    ${optionalString cfg.refind.hidpi ''"font fonts/liberation-mono-regular-24.png",''}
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

def emit_gen(gen, prefix):
    g = gens[gen]
    if g["base"]:
        emit_entry(f"NixOS {prefix} (Gen {gen})", g["base"])
    for spec, path in g["specs"]:
        emit_entry(f"NixOS {prefix} {spec_label(spec)} (Gen {gen})", path)

if len(order) >= 1:
    emit_gen(order[0], "Current")
if len(order) >= 2:
    emit_gen(order[1], "Previous")
if known_good:
    kg = parse_entry(known_good)
    m = re.search(r"Generation (\d+)", kg.get("version", ""))
    emit_entry(f"NixOS Known Good (Gen {m.group(1)})" if m else "NixOS Known Good", known_good)

if os.path.exists("/boot/EFI/systemd/${systemdBootEfi}"):
    lines.extend([
        'menuentry "systemd-boot (All Gens / Fallback)" {',
        "    icon /EFI/refind/themes/rEFInd-minimal/icons/os_linux_light.png",
        "    loader /EFI/systemd/${systemdBootEfi}",
        "}",
        "",
    ])

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines))
PY

    BOOT_SRC="$(${pkgs.util-linux}/bin/findmnt -n -o SOURCE /boot || true)"
    if [ -n "$BOOT_SRC" ] && [ -e "$BOOT_SRC" ]; then
      PART_NUM="$(${pkgs.util-linux}/bin/lsblk -no PARTN "$BOOT_SRC" 2>/dev/null | head -n1 || true)"
      PKNAME="$(${pkgs.util-linux}/bin/lsblk -no PKNAME "$BOOT_SRC" 2>/dev/null | head -n1 || true)"
      if [ -n "$PART_NUM" ] && [ -n "$PKNAME" ] && [ -e "/dev/$PKNAME" ]; then
        EFIVAR_OUT="$(${pkgs.efibootmgr}/bin/efibootmgr -v 2>/dev/null || true)"
        REFIND_LINE="$(echo "$EFIVAR_OUT" | ${pkgs.gnugrep}/bin/grep -i "rEFInd Boot Manager" | head -n1 || true)"
        REFIND_NUM="$(echo "$REFIND_LINE" | ${pkgs.gnused}/bin/sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' || true)"
        if [ -n "$REFIND_NUM" ] && ! echo "$REFIND_LINE" | ${pkgs.gnugrep}/bin/grep -qi "${bootLoaderEfi}"; then
          ${pkgs.efibootmgr}/bin/efibootmgr -b "$REFIND_NUM" -B >/dev/null 2>&1 || true
          REFIND_NUM=""
        fi
        if [ -z "$REFIND_NUM" ]; then
          ${pkgs.efibootmgr}/bin/efibootmgr -c -d "/dev/$PKNAME" -p "$PART_NUM" -L "rEFInd Boot Manager" -l '\EFI\refind\${bootLoaderEfi}' >/dev/null 2>&1 || true
          EFIVAR_OUT="$(${pkgs.efibootmgr}/bin/efibootmgr -v 2>/dev/null || true)"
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

${optionalString cfg.secureBoot.enable ''
  # Sign rEFInd, systemd-boot fallback, known-good kernel, and NixOS kernels
  # when sbctl keys exist in /var/lib/sbctl.
  if [ -d /var/lib/sbctl/keys ]; then
    for efi in \
      "$REFIND_DIR/${refindEfi}" \
      /boot/EFI/BOOT/BOOTAA64.EFI \
      /boot/EFI/BOOT/BOOTX64.EFI \
      /boot/EFI/systemd/${systemdBootEfi} \
      /boot/EFI/known-good/kernel.efi \
      /boot/EFI/nixos/*-Image.efi \
      /boot/EFI/nixos/*-vmlinuz*.efi; do
      [ -f "$efi" ] || continue
      if ! ${pkgs.sbctl}/bin/sbctl verify "$efi" 2>&1 | ${pkgs.gnugrep}/bin/grep -q "is signed"; then
        if ! ${pkgs.sbctl}/bin/sbctl sign -s "$efi"; then
          echo "ERROR: failed to sign $efi — aborting syncRefindConf to avoid staging unsigned EFI" >&2
          exit 1
        fi
      fi
    done
  fi
  ${optionalString isAarch64 ''
    # Install Microsoft-signed shim + MokManager (never sbctl-sign these) and
    # stage signed rEFInd as grubaa64.efi plus MOK.cer for easy enrollment.
    install -m 0644 ${shimAa64Pkg}/shimaa64.efi "$REFIND_DIR/shimaa64.efi"
    install -m 0644 ${shimAa64Pkg}/mmaa64.efi "$REFIND_DIR/mmaa64.efi"
    install -m 0644 ${shimAa64Pkg}/fbaa64.efi "$REFIND_DIR/fbaa64.efi"
    if [ -f "$REFIND_DIR/${refindEfi}" ]; then
      cp -f "$REFIND_DIR/${refindEfi}" "$REFIND_DIR/grubaa64.efi"
    fi
    if [ -f /var/lib/sbctl/keys/db/db.pem ]; then
      ${pkgs.openssl}/bin/openssl x509 -outform DER -in /var/lib/sbctl/keys/db/db.pem -out "$REFIND_DIR/MOK.cer"
      chmod 0644 "$REFIND_DIR/MOK.cer"
    elif [ -f /var/lib/sbctl/keys/db/db.der ]; then
      install -m 0644 /var/lib/sbctl/keys/db/db.der "$REFIND_DIR/MOK.cer"
    fi
  ''}
''}
  '';

  pinKnownGood = pkgs.writeShellScriptBin "pin-known-good" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.util-linux ]}:$PATH"

    if [ "$(id -u)" -ne 0 ]; then
      echo "ERROR: run as root (sudo pin-known-good [gen|system-path])" >&2
      exit 1
    fi

    if ! mountpoint -q /boot; then
      echo "ERROR: /boot is not mounted" >&2
      exit 1
    fi

    TARGET="''${1:-/run/booted-system}"
    if [[ "$TARGET" =~ ^[0-9]+$ ]]; then
      TARGET="/nix/var/nix/profiles/system-''${TARGET}-link"
    fi
    SYS="$(readlink -f "$TARGET")"
    if [ ! -x "$SYS/init" ] || [ ! -r "$SYS/kernel" ] || [ ! -r "$SYS/initrd" ]; then
      echo "ERROR: $SYS does not look like a NixOS system closure" >&2
      exit 1
    fi

    KERNEL="$(readlink -f "$SYS/kernel")"
    INITRD="$(readlink -f "$SYS/initrd")"
    PARAMS="$(tr '\n' ' ' < "$SYS/kernel-params" | sed 's/[[:space:]]\+/ /g; s/ $//')"
    NIXOS_VER="$(cat "$SYS/nixos-version" 2>/dev/null || echo unknown)"
    KVER="$(basename "$(dirname "$KERNEL")" | sed -n 's/^[0-9a-z]*-linux-//p')"
    MACHINE_ID="$(cat /etc/machine-id 2>/dev/null || true)"

    GEN=""
    for link in /nix/var/nix/profiles/system-*-link; do
      [ -L "$link" ] || continue
      if [ "$(readlink -f "$link")" = "$SYS" ]; then
        n="$(basename "$link" | sed -n 's/^system-\([0-9]\+\)-link$/\1/p')"
        if [ -n "$n" ] && { [ -z "$GEN" ] || [ "$n" -gt "$GEN" ]; }; then
          GEN="$n"
        fi
      fi
    done

    # Pin GC root so nix-collect-garbage never deletes this system closure.
    ln -sfn "$SYS" /nix/var/nix/gcroots/known-good
    rm -f /nix/var/nix/gcroots/slu-known-good

    # Copy kernel + initrd out of /EFI/nixos so systemd-boot never prunes them.
    mkdir -p /boot/EFI/known-good /boot/loader/entries
    rm -f /boot/EFI/known-good/kernel.efi.tmp /boot/EFI/known-good/initrd.efi.tmp
    cp -f "$KERNEL" /boot/EFI/known-good/kernel.efi.tmp
    cp -f "$INITRD" /boot/EFI/known-good/initrd.efi.tmp
    mv -f /boot/EFI/known-good/kernel.efi.tmp /boot/EFI/known-good/kernel.efi
    mv -f /boot/EFI/known-good/initrd.efi.tmp /boot/EFI/known-good/initrd.efi

    VER_LINE="''${GEN:+Generation $GEN }NixOS $NIXOS_VER''${KVER:+ (Linux $KVER)}, pinned $(date +%Y-%m-%d)"
    {
      echo "title NixOS Known Good"
      echo "sort-key 00-known-good"
      echo "version $VER_LINE"
      echo "linux /EFI/known-good/kernel.efi"
      echo "initrd /EFI/known-good/initrd.efi"
      echo "options init=$SYS/init $PARAMS"
      if [ -n "$MACHINE_ID" ]; then
        echo "machine-id $MACHINE_ID"
      fi
    } > /boot/loader/entries/00-known-good.conf.tmp
    mv -f /boot/loader/entries/00-known-good.conf.tmp /boot/loader/entries/00-known-good.conf

    # Sign kernel.efi with sbctl and refresh rEFInd menuentries.
    ${syncRefindConf}

    echo "Pinned known-good: $VER_LINE"
    echo "  closure : $SYS"
    echo "  gcroot  : /nix/var/nix/gcroots/known-good"
    echo "  entry   : /boot/loader/entries/00-known-good.conf"
  '';
in
{
  options.${namespace}.system.boot-polish = with types; {
    enable = mkBoolOpt false "Whether to enable polished boot (rEFInd + quiet Plymouth bgrt + LUKS idle poweroff)";
    refind = {
      enable = mkBoolOpt true "Whether to install dark rEFInd boot menu with systemd-boot fallback";
      hidpi = mkBoolOpt true "Use HiDPI rEFInd icon and font sizes (256/96/24pt vs 128/48 native)";
    };
    plymouth.enable = mkBoolOpt true "Whether to enable quiet Plymouth bgrt splash";
    secureBoot.enable = mkBoolOpt false "Whether to install sbctl and auto-sign rEFInd/systemd-boot/kernel EFIs when keys exist";
    luksPoweroff = {
      enable = mkBoolOpt false "Whether to power off if LUKS prompt sits untouched";
      device = mkOpt str defaultLuksDevice "LUKS mapper device name under /dev/mapper/";
      timeout = mkOpt str "5min" "Idle timeout before powering off at LUKS prompt";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    (mkIf cfg.plymouth.enable {
      boot.plymouth = {
        enable = true;
        theme = "bgrt";
      };
      boot.consoleLogLevel = 1;
      boot.initrd.verbose = false;
      boot.kernelParams = [
        "quiet"
        "loglevel=1"
        "udev.log_level=3"
        "rd.systemd.show_status=auto"
      ];
    })

    (mkIf cfg.refind.enable {
      boot.loader.systemd-boot.extraInstallCommands = mkIf config.boot.loader.systemd-boot.enable ''
        ${syncRefindConf}
      '';

      system.activationScripts.installRefind = {
        deps = [ "specialfs" ];
        text = ''
          ${syncRefindConf} || echo "warning: installRefind failed; systemd-boot remains intact" >&2
        '';
      };

      systemd.paths.sync-refind = {
        description = "Watch /boot/loader/entries for NixOS generation updates";
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathChanged = "/boot/loader/entries";
      };

      environment.systemPackages = [ pinKnownGood ];

      systemd.services.sync-refind = {
        description = "Sync rEFInd menuentries from systemd-boot entries";
        wantedBy = [ "multi-user.target" ];
        unitConfig = {
          ConditionPathExists = "/boot/loader/entries";
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${syncRefindConf}";
        };
      };
    })

    (mkIf cfg.secureBoot.enable {
      environment.systemPackages = [ pkgs.sbctl ];
    })

    (mkIf cfg.luksPoweroff.enable {
      boot.initrd.systemd.timers."luks-idle-poweroff" = {
        wantedBy = [ "initrd.target" ];
        conflicts = [ "cryptsetup.target" ];
        timerConfig = {
          OnActiveSec = cfg.luksPoweroff.timeout;
          Unit = "luks-idle-poweroff.service";
        };
      };
      boot.initrd.systemd.services."luks-idle-poweroff" = {
        unitConfig.ConditionPathExists = "!/dev/mapper/${cfg.luksPoweroff.device}";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.systemd}/bin/systemctl poweroff --no-block";
        };
      };
    })

    (mkIf (config.boot.initrd.systemd.fido2.enable && luksNames != [ ]) {
      specialisation.passphrase.configuration = {
        boot.initrd.systemd.fido2.enable = mkForce false;
        boot.initrd.luks.devices = listToAttrs (
          map (name: nameValuePair name { crypttabExtraOpts = mkForce [ ]; }) luksNames
        );
      };
    })
  ]);
}
