{
  options,
  config,
  lib,
  pkgs,
  inputs,
  namespace,
  osConfig ? null,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.suites.terminal-env;
in
{
  options.${namespace}.suites.terminal-env = with types; {
    enable = mkBoolOpt false "Whether or not to enable common terminal-env configuration.";
  };

  config = mkIf cfg.enable {
    ${namespace} = {
      cli-apps = {
        helix = enabled;
        atuin = {
          enable = true;
          # systemd user services need a user manager — containers have none
          daemon = mkIf (osConfig != null) true;
          autoLogin = mkIf (osConfig != null) true;
          username = mkIf (osConfig != null) "kylepzak";
          passwordPath = mkIf (osConfig != null) osConfig.sops.secrets.kylepzak_atuin_password.path;
          keyPath = mkIf (osConfig != null) osConfig.sops.secrets.kylepzak_atuin_key.path;

        };
        zoxide = enabled;
        zellij = enabled;
        herdr = {
          enable = true;
          integrations = [ "pi" "antigravity-cli" ];
          plugins = {
            mirror = {
              enable = true;
              repo = "nikok6/herdr-mirror";
            };
          };
        };
        # QOL cli
        bat = enabled;
        eza = enabled;
        ripgrep = enabled;
      };

      tools = {
        alacritty = enabled;
        git = {
          enable = true;
          userEmail = "6314611+ProjectInitiative@users.noreply.github.com";
          signingKeyFormat = "ssh";
          # TODO: Make this not hardcoded
          signingKey = "/home/kylepzak/.ssh/id_ed25519.pub";
        };
      };
    };
    home = {
      packages = with pkgs; [
        appimage-run
        htop
        # Wrap btop on Linux so dlopen("libnvidia-ml.so.1") finds NixOS's
        # GPU driver libs without pulling in the full CUDA toolkit.
        (
          if pkgs.stdenv.isLinux then
            pkgs.symlinkJoin {
              name = "btop-gpu";
              paths = [ pkgs.btop ];
              nativeBuildInputs = [ pkgs.makeWrapper ];
              postBuild = ''
                wrapProgram $out/bin/btop --suffix LD_LIBRARY_PATH : /run/opengl-driver/lib
              '';
            }
          else
            pkgs.btop
        )
        # busybox
        dool
        doggo
        dust
        fd
        jq
        glow
        pkgs.${namespace}.leaf
        pkgs.${namespace}.tern
        herdr
        mtr
        ncdu
        icdiff
        usbutils
        # rclone usage on interactive hosts goes through
        # security.bitwarden's `rclone-load` (config from the vault, tmpfs,
        # single-command lifetime) — see modules/home/security/bitwarden
        rclone
        magic-wormhole-rs
        file
        zstd
        xh
        #TODO: add config for yazi
        yazi
        pkgs.${namespace}.flatten-directory
        pkgs.${namespace}.standardize-files
        pkgs.${namespace}.remote-drive-info
        pkgs.${namespace}.health-report
        pkgs.${namespace}.interactive-mv
        pkgs.${namespace}.hdd-burnin
        pkgs.${namespace}.img-key-injector
        pkgs.${namespace}.nixos-image-mount
        # pkgs.${namespace}.mc
      ];

      # Keep ~/.config/tern/settings.json writable for UI prefs (font_size,
      # opacity, etc.) while declaratively merging our custom keybinds.
      activation.ternKeybinds = inputs.home-manager.lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        tern_dir="${config.xdg.configHome}/tern"
        tern_cfg="$tern_dir/settings.json"
        mkdir -p "$tern_dir"
        if [ ! -f "$tern_cfg" ]; then
          printf '{}\n' > "$tern_cfg"
        fi
        tmp="$(mktemp "$tern_cfg.XXXXXX")"
        ${pkgs.jq}/bin/jq --argjson kb '${builtins.toJSON {
          "ctrl+alt+h" = "focus_pane:left";
          "ctrl+alt+j" = "focus_pane:down";
          "ctrl+alt+k" = "focus_pane:up";
          "ctrl+alt+l" = "focus_pane:right";
          "ctrl+shift+h" = "previous_tab";
          "ctrl+shift+l" = "next_tab";
        }}' '.keybinds = ((.keybinds // {}) * $kb)' "$tern_cfg" > "$tmp"
        mv "$tmp" "$tern_cfg"
      '';
    };

    systemd.user.services.tern-remote = {
      Unit = {
        Description = "Tern remote session server (local/Tailscale only, no relay/STUN)";
        After = [ "network-online.target" ];
      };
      Service = {
        ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 %h/.config/tern";
        ExecStart = "${pkgs.${namespace}.tern}/bin/tern remote serve --user --relay none --no-stun --no-portmap --authorized-keys %h/.config/tern/authorized_keys";
        Restart = "on-failure";
        RestartSec = 2;
      };
      Install = {
        WantedBy = [ "default.target" ];
      };
    };
  };
}
