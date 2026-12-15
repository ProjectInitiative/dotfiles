{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:

with lib;
with lib.${namespace};

let
  cfg = config.${namespace}.services.power-profile-manager;
in
{
  options.${namespace}.services.power-profile-manager = {
    enable = mkEnableOption "GNOME Power Profile Manager Service";
  };

  config = mkIf cfg.enable {
    systemd.user.services.power-profile-manager = {
      description = "GNOME Power Profile Manager";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];

      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.writeShellScriptBin "power-profile-manager" ''
          #!/usr/bin/env bash
          set -u

          PREV_PROFILE=""

          apply_profile() {
            local on_ac="false"
            local bat_pct=100
            local desired

            for ps in /sys/class/power_supply/*; do
              [ -d "$ps" ] || continue
              local ptype
              ptype="$(cat "$ps/type" 2>/dev/null || true)"
              if [ "$ptype" = "Mains" ] && [ "$(cat "$ps/online" 2>/dev/null || echo 0)" = "1" ]; then
                on_ac="true"
              elif [ "$ptype" = "Battery" ] && [ -r "$ps/capacity" ]; then
                bat_pct="$(cat "$ps/capacity" 2>/dev/null || echo 100)"
              fi
            done

            if [ "$on_ac" = "true" ]; then
              desired="performance"
            elif [ "$bat_pct" -le 40 ]; then
              desired="power-saver"
            else
              desired="balanced"
            fi

            if [ "$desired" != "$PREV_PROFILE" ]; then
              if ${pkgs.power-profiles-daemon}/bin/powerprofilesctl set "$desired"; then
                echo "Power state (ac=$on_ac, bat=$bat_pct%): switched to $desired"
                PREV_PROFILE="$desired"
              fi
            fi
          }

          echo "Starting event-driven power profile manager..."
          apply_profile

          # Block on UPower events (0% CPU while idle; reacts immediately on AC/battery changes)
          ${pkgs.upower}/bin/upower --monitor | while IFS= read -r _line; do
            apply_profile
          done
        ''}/bin/power-profile-manager";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # Add powerprofilesctl package
    environment.systemPackages = with pkgs; [
      power-profiles-daemon
      acpi
    ];

    # Enable power-profiles-daemon service
    services.power-profiles-daemon.enable = true;
  };
}
