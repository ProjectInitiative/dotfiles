{
  config,
  lib,
  namespace,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.${namespace}.services.hdd-tuning;

  wcacheMode = if cfg.writeCache == "off" then "write through" else "write back";
  wcacheWant = if cfg.writeCache == "off" then "Disabled" else "Enabled";
  apmArg = toString cfg.apm;

  tuneScript = pkgs.writeShellApplication {
    name = "hdd-tuning";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      smartmontools
    ];
    text = ''
      set -euo pipefail

      tune_dev() {
        local dev_name="$1"
        local sys_block="/sys/block/$dev_name"
        local dev_path="/dev/$dev_name"

        [[ -b "$dev_path" ]] || return 0
        [[ -r "$sys_block/queue/rotational" ]] || return 0
        [[ "$(cat "$sys_block/queue/rotational")" == "1" ]] || return 0

        local info=""
        info="$(smartctl -g wcache -g apm "$dev_path" 2>&1 || true)"

        # Write cache
        if echo "$info" | grep -q "Write cache is:.*${wcacheWant}"; then
          echo "$dev_path: write cache already ${wcacheWant}"
        else
          echo "$dev_path: setting write cache -> ${cfg.writeCache}"
          smartctl -s "wcache,${cfg.writeCache}" "$dev_path"
        fi

        # Keep the Linux block layer's queue flag in sync with the drive so
        # filesystems (e.g. bcachefs) don't emit unnecessary SYNCHRONIZE CACHE
        # flushes after toggling wcache via smartctl.
        if [[ -w "$sys_block/queue/write_cache" ]]; then
          if [[ "$(cat "$sys_block/queue/write_cache")" != "${wcacheMode}" ]]; then
            echo "$dev_path: setting queue/write_cache -> ${wcacheMode}"
            echo "${wcacheMode}" > "$sys_block/queue/write_cache"
          fi
        fi

        # APM (skip drives that report Unavailable/Unsupported, e.g. Seagate Exos)
        ${
          if apmArg == "off" then
            ''
              if echo "$info" | grep -qE "APM feature is:[[:space:]]*(Unavailable|Disabled)"; then
                echo "$dev_path: APM unavailable or already disabled"
              elif echo "$info" | grep -qE "APM level is:"; then
                echo "$dev_path: disabling APM"
                smartctl -s apm,off "$dev_path"
              fi
            ''
          else
            ''
              if echo "$info" | grep -qE "APM feature is:[[:space:]]*Unavailable"; then
                echo "$dev_path: APM unavailable, skipping"
              elif ! echo "$info" | grep -qE "APM level is:[[:space:]]*${apmArg}( |$)"; then
                echo "$dev_path: setting APM -> ${apmArg}"
                smartctl -s "apm,${apmArg}" "$dev_path"
              fi
            ''
        }
      }

      if [[ "$#" -gt 0 ]]; then
        for arg in "$@"; do
          tune_dev "''${arg#/dev/}"
        done
      else
        for sys in /sys/block/sd*; do
          [[ -e "$sys" ]] || continue
          tune_dev "$(basename "$sys")"
        done
      fi
    '';
  };
in
{
  options.${namespace}.services.hdd-tuning = {
    enable = mkEnableOption "keep rotational HDD write-cache and APM settings in sync via smartctl";

    writeCache = mkOption {
      type = types.enum [
        "off"
        "on"
      ];
      default = "off";
      description = ''
        Desired drive write-cache state for all rotational /dev/sd* HDDs.
        Also syncs /sys/block/<dev>/queue/write_cache ("write through" / "write back").
        Default "off" prevents SYNCHRONIZE CACHE flush storms on mixed Seagate/Toshiba pools.
      '';
    };

    apm = mkOption {
      type = types.either (types.enum [ "off" ]) (types.ints.between 1 254);
      default = "off";
      description = ''
        Desired APM setting for rotational /dev/sd* HDDs that support APM.
        Drives without APM support (e.g. Seagate ST16000NM005G) are skipped cleanly.
      '';
    };
  };

  config = mkIf cfg.enable {
    systemd.services.hdd-tuning = {
      description = "Sync rotational HDD write-cache and APM settings";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${tuneScript}/bin/hdd-tuning";
      };
    };

    systemd.services."hdd-tuning@" = {
      description = "Sync rotational HDD write-cache and APM settings on /dev/%i";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${tuneScript}/bin/hdd-tuning %i";
      };
    };

    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", TAG+="systemd", ENV{SYSTEMD_WANTS}+="hdd-tuning@%k.service"
    '';
  };
}
