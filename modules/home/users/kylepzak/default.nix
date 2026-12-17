{
  lib,
  pkgs,
  config,
  osConfig ? { },
  format ? "unknown",
  namespace,
  inputs,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.users.kylepzak;
  gnomeEnabled =
    osConfig != null
    && osConfig ? services.desktopManager.gnome.enable
    && osConfig.services.desktopManager.gnome.enable;
  # null-guard for standalone-HM (container) contexts
  sops = if osConfig != null then osConfig.sops else null;
in
{
  options.${namespace}.users.kylepzak = with types; {
    enable = mkBoolOpt false "Whether or not to enable common user config.";
    includeSSH = mkBoolOpt true "Whether or not to include the SSH key provisioning";
  };

  config = mkIf cfg.enable {

    projectinitiative = {

      home = {
        enable = true;
      };

      user = {
        enable = true;
      };

      browsers = {
        firefox = enabled;
        chrome = enabled;
        chromium = enabled;
        librewolf = enabled;
        ladybird = disabled;
        tor = enabled;
      };

      suites = {
        ai = enabled;
        terminal-env = enabled;
        # TODO: non-host specific items should eventually be removed
        # development.enable = false;
        backup = enabled;
        messengers = enabled;
        digital-creation = enabled;
      };

      cli-apps = {
        zsh = enabled;
        nix = enabled;
        home-manager = enabled;
        herdr = enabled;
      };

      security = {
        sops = enabled;
        bitwarden = {
          enable = true;
          kubernetes.kubeconfigItem = "3ab9fe60-6a48-477b-bf2d-b4d10040ae6c";
          rclone.configItem = "9e164eb1-f3de-4608-97fe-b4d100407013";
          sops.keyItem = "d9b150b5-16cc-4984-9230-b4da003f8e37";
          bao = {
            tokenItem = "db6764da-f16c-4325-ae2a-b4e201561ca8";
            address = "http://openbao-ts.taildeab2.ts.net";
            namespace = "production";
          };
        };
      };

      tools = {
        ghostty = enabled;
      };

      user.authorized-keys = builtins.readFile inputs.ssh-pub-keys;

    };

    # config = {
    #   user.authorized-keys = inputs.ssh-pub-keys;
    # };

    # systemd.user.services.setup-sops-age = {
    #   Unit = {
    #     Description = "Set up SOPS age key from SSH key";
    #     After = [ "default.target" ];
    #   };

    #   Service = {
    #     Type = "oneshot";
    #     ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p %h/.config/sops/age";
    #     ExecStart = "${pkgs.ssh-to-age}/bin/ssh-to-age -private-key -i %h/.ssh/id_ed25519 -o %h/.config/sops/age/keys.txt";
    #     RemainAfterExit = true;
    #   };

    #   Install = {
    #     WantedBy = [ "default.target" ];
    #   };
    # };

    systemd.user.services.generate-ssh-public-key =
      let
        # Write the logic to a separate script file. This avoids all quoting issues.
        script = pkgs.writeShellScript "generate-ssh-pub-key" ''
          #!${pkgs.bash}/bin/bash
          set -euo pipefail

          PRIVATE_KEY="$HOME/.ssh/id_ed25519"
          PUBLIC_KEY="$HOME/.ssh/id_ed25519.pub"

          if [ -f "$PRIVATE_KEY" ] && [ ! -s "$PUBLIC_KEY" ]; then
            # Use the full path to the 'echo' command from the coreutils package
            ${pkgs.coreutils}/bin/echo "Generating SSH public key: $PUBLIC_KEY"

            # Use the full path to each command from its respective package
            ${pkgs.openssh}/bin/ssh-keygen -y -f "$PRIVATE_KEY" > "$PUBLIC_KEY.tmp"
            ${pkgs.coreutils}/bin/mv "$PUBLIC_KEY.tmp" "$PUBLIC_KEY"
            ${pkgs.coreutils}/bin/chmod 644 "$PUBLIC_KEY"
          fi
        '';
      in
      {
        Unit = {
          Description = "Generate SSH public key from sops private key";
        };
        Service = {
          Type = "oneshot";
          # Execute the generated script file directly.
          ExecStart = "${script}";
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };

    programs.gnome-shell = let
      gnomeExtensionPotd = pkgs.stdenvNoCC.mkDerivation {
        pname = "gnome-shell-extension-potd";
        version = "unstable-2026-12-14";
        src = pkgs.fetchFromGitHub {
          owner = "dmachard";
          repo = "gnome-extension-potd";
          rev = "main";
          hash = "sha256-I00zXSwuPYbYnFxrc1Dts+jT7qKyLEAw9sq7v1kIDJA=";
        };
        nativeBuildInputs = [ pkgs.glib pkgs.python3 ];
        postPatch = ''
          python3 -c '
          import json
          with open("metadata.json") as f: d = json.load(f)
          d["session-modes"] = ["user", "unlock-dialog"]
          with open("metadata.json", "w") as f: json.dump(d, f, indent=2)
          '
          substituteInPlace extension.js \
            --replace-fail "this._refresh();" \
              "this._refresh();
              this._sessionModeId = Main.sessionMode.connect('updated', () => {
                  if (!this._lastMetadata)
                      return;
                  GLib.timeout_add(GLib.PRIORITY_DEFAULT, 150, () => {
                      if (this._overlay && this._lastMetadata)
                          this._overlay.show(this._lastMetadata);
                      return GLib.SOURCE_REMOVE;
                  });
              });" \
            --replace-fail "this._overlay?.hide();" \
              "if (this._sessionModeId) {
                  Main.sessionMode.disconnect(this._sessionModeId);
                  this._sessionModeId = null;
              }
              this._overlay?.hide();" \
            --replace-fail "if (this._lastSuccessKey === sliceKey)" \
              "const _cacheFile = GLib.build_filenamev([GLib.get_user_cache_dir(), \"potd-last-state.json\"]);
              if (!this._lastSuccessKey && GLib.file_test(_cacheFile, GLib.FileTest.EXISTS)) {
                  try {
                      const [, _raw] = GLib.file_get_contents(_cacheFile);
                      const _saved = JSON.parse(new TextDecoder().decode(_raw));
                      this._lastSuccessKey = _saved.sliceKey ?? null;
                      this._lastMetadata = _saved.metadata ?? null;
                  } catch {}
              }
              if (this._lastSuccessKey === sliceKey) {
                  if (this._lastMetadata)
                      this._overlay?.show(this._lastMetadata);
                  return;
              }
              if (false)" \
            --replace-fail "this._lastSuccessKey = sliceKey;" \
              "this._lastSuccessKey = sliceKey;
              this._lastMetadata = metadata;
              try {
                  GLib.mkdir_with_parents(GLib.get_user_cache_dir(), 0o755);
                  GLib.file_set_contents(_cacheFile, JSON.stringify({ sliceKey, metadata }));
              } catch {}"
          cat <<'EOF' > overlay.js
          import St from 'gi://St';
          import GLib from 'gi://GLib';
          import Clutter from 'gi://Clutter';
          import Pango from 'gi://Pango';
          import * as Main from 'resource:///org/gnome/shell/ui/main.js';

          const BOX_WIDTH = 450;
          const BOX_MARGIN = 20;
          const LABEL_WIDTH = BOX_WIDTH - 48;

          export class Overlay {
              constructor() {
                  this._container = null;
                  this._containerDestroyId = 0;
                  this._badge = null;
                  this._card = null;
                  this._idleId = 0;
              }

              show(metadata) {
                  this.hide();

                  const lockDialog = Main.sessionMode.currentMode === 'unlock-dialog'
                      ? Main.screenShield?._dialog
                      : null;
                  const bgGroup = lockDialog ?? Main.layoutManager.backgroundGroup ?? Main.layoutManager._backgroundGroup;
                  if (!bgGroup)
                      return;

                  this._container = new St.BoxLayout({
                      vertical: true,
                      reactive: true,
                      track_hover: true,
                      opacity: 0,
                  });
                  this._containerDestroyId = this._container.connect('destroy', () => {
                      this._containerDestroyId = 0;
                      this._container = null;
                      this._badge = null;
                      this._card = null;
                  });

                  this._badge = new St.Label({
                      text: 'i',
                      style_class: 'potd-info-badge',
                      x_align: Clutter.ActorAlign.START,
                  });
                  this._container.add_child(this._badge);

                  this._card = new St.BoxLayout({
                      vertical: true,
                      style_class: 'potd-overlay',
                      width: BOX_WIDTH,
                      visible: false,
                  });

                  if (metadata.title)
                      this._addLabel(metadata.title, 'potd-overlay-title');

                  const parts = [];
                  if (metadata.description)
                      parts.push(metadata.description.trim());
                  if (metadata.author)
                      parts.push("© " + metadata.author.replace(/[©()]/g, "").trim());
                  if (parts.length)
                      this._addLabel(parts.join('\n'), 'potd-overlay-subtitle');

                  this._container.add_child(this._card);

                  this._container.connect('notify::hover', () => {
                      if (!this._card || !this._badge)
                          return;
                      const hovered = this._container.hover;
                      this._card.visible = hovered;
                      this._badge.visible = !hovered;
                      this._syncSize();
                  });

                  bgGroup.add_child(this._container);

                  const monitor = Main.layoutManager.primaryMonitor ?? Main.layoutManager.monitors?.[0];
                  this._container.set_position(
                      (monitor?.x ?? 0) + BOX_MARGIN,
                      (Main.panel ? Main.panel.y + Main.panel.height : 0) + BOX_MARGIN
                  );

                  this._idleId = GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
                      this._idleId = 0;
                      this._syncSize();
                      return GLib.SOURCE_REMOVE;
                  });

                  this._container.ease({
                      opacity: 255,
                      duration: 400,
                      mode: Clutter.AnimationMode.EASE_OUT_QUAD,
                  });
              }

              _syncSize() {
                  if (!this._container)
                      return;
                  const targetW = this._card?.visible ? BOX_WIDTH : -1;
                  const [, natWidth] = this._container.get_preferred_width(-1);
                  const [, natHeight] = this._container.get_preferred_height(targetW);
                  this._container.set_size(this._card?.visible ? BOX_WIDTH : natWidth, natHeight);
              }

              _addLabel(text, styleClass) {
                  const label = new St.Label({ text, style_class: styleClass, width: LABEL_WIDTH });
                  label.clutter_text.line_wrap = true;
                  label.clutter_text.ellipsize = Pango.EllipsizeMode.NONE;
                  this._card.add_child(label);
              }

              hide() {
                  if (this._idleId) {
                      GLib.source_remove(this._idleId);
                      this._idleId = 0;
                  }
                  this._container?.destroy();
                  this._container = null;
                  this._badge = null;
                  this._card = null;
              }
          }
          EOF
          cat <<'EOF' >> stylesheet.css

          .potd-info-badge {
              background-color: rgba(25, 25, 25, 0.55);
              border: 1px solid rgba(255, 255, 255, 0.25);
              border-radius: 999px;
              color: rgba(255, 255, 255, 0.9);
              font-size: 14px;
              font-weight: bold;
              padding: 4px 11px;
              text-align: center;
          }
          EOF
        '';
        installPhase = ''
          mkdir -p "$out/share/gnome-shell/extensions/potd@dmachard.dev"
          cp -r . "$out/share/gnome-shell/extensions/potd@dmachard.dev/"
          glib-compile-schemas "$out/share/gnome-shell/extensions/potd@dmachard.dev/schemas"
        '';
        passthru.extensionUuid = "potd@dmachard.dev";
      };
      gnomeExtensionLockscreen = pkgs.gnomeExtensions.lockscreen-extension.overrideAttrs (old: {
        postInstall = (old.postInstall or "") + ''
          cat <<'EOF' >> "$out/share/gnome-shell/extensions/lockscreen-extension@pratap.fastmail.fm/stylesheet.css"

          /* High-contrast lock screen clock, username, and password entry
             (lives here because user-only extensions unload on lock) */
          .unlock-dialog .unlock-dialog-clock {
              background-color: rgba(15, 18, 25, 0.65);
              border: 1px solid rgba(255, 255, 255, 0.25);
              border-radius: 20px;
              padding: 16px 32px;
          }

          .unlock-dialog .unlock-dialog-clock-time,
          .unlock-dialog .unlock-dialog-clock-date,
          .unlock-dialog .unlock-dialog-clock-hint,
          .unlock-dialog .login-dialog-message {
              color: #ffffff;
              text-shadow: 0 2px 6px rgba(0, 0, 0, 0.9);
          }

          .unlock-dialog .user-widget-label,
          .unlock-dialog .login-dialog-username {
              background-color: rgba(15, 18, 25, 0.70);
              border: 1px solid rgba(255, 255, 255, 0.25);
              border-radius: 999px;
              color: #ffffff;
              padding: 4px 18px;
              text-shadow: 0 1px 4px rgba(0, 0, 0, 0.9);
          }

          .unlock-dialog StEntry,
          .unlock-dialog .login-dialog-prompt-entry {
              background-color: rgba(15, 18, 25, 0.85);
              border: 1.5px solid rgba(255, 255, 255, 0.75);
              border-radius: 10px;
              color: #ffffff;
              caret-color: #ffffff;
          }

          .unlock-dialog StEntry:focus,
          .unlock-dialog .login-dialog-prompt-entry:focus {
              background-color: rgba(15, 18, 25, 0.94);
              border: 2px solid #7aa2f7;
          }
          EOF
        '';
      });
      gnomeExtensionQuakeTerminal = pkgs.gnomeExtensions.quake-terminal.overrideAttrs (old: {
        postInstall = (old.postInstall or "") + ''
          substituteInPlace "$out/share/gnome-shell/extensions/quake-terminal@diegodario88.github.io/quake-mode.js" \
            --replace-fail "if (source.focus_window === this.terminalWindow) {" \
              'const focusedId = source.focus_window?.get_gtk_application_id?.() || source.focus_window?.get_wm_class?.() || "";
    if (focusedId === "io.github.bugaevc.wl-clipboard") {
      return;
    }

    if (source.focus_window === this.terminalWindow) {'
        '';
      });
      # GNOME/Mutter lacks wlr-data-control / ext-data-control, so wl-clipboard
      # spawns a tiny 1x1 window (io.github.bugaevc.wl-clipboard) to grab focus.
      # Activate ONLY that window on window-demands-attention and restore the
      # previously focused window as soon as wl-clipboard exits.
      gnomeExtensionWlClipboardFocus = pkgs.stdenvNoCC.mkDerivation {
        pname = "gnome-shell-extension-wl-clipboard-focus";
        version = "1.0.0";
        dontUnpack = true;
        installPhase = ''
          ext="$out/share/gnome-shell/extensions/wl-clipboard-focus@projectinitiative.dev"
          mkdir -p "$ext"
          cat <<'EOF' > "$ext/metadata.json"
          {
            "uuid": "wl-clipboard-focus@projectinitiative.dev",
            "name": "wl-clipboard Focus Helper",
            "description": "Auto-activates io.github.bugaevc.wl-clipboard on GNOME Wayland so wl-copy/wl-paste work without hanging.",
            "shell-version": ["48", "49", "50", "51"]
          }
          EOF
          cat <<'EOF' > "$ext/extension.js"
          import * as Main from 'resource:///org/gnome/shell/ui/main.js';
          import { Extension } from 'resource:///org/gnome/shell/extensions/extension.js';

          export default class WlClipboardFocusExtension extends Extension {
              enable() {
                  this._id = global.display.connect('window-demands-attention', (_d, win) => {
                      if (!win)
                          return;
                      const id = win.get_gtk_application_id?.() || win.get_wm_class?.() || "";
                      if (id === 'io.github.bugaevc.wl-clipboard') {
                          const prev = global.display.focus_window;
                          if (prev && prev !== win) {
                              const uId = win.connect('unmanaged', () => {
                                  win.disconnect(uId);
                                  if (prev.get_display?.() && !prev.is_hidden?.())
                                      Main.activateWindow(prev);
                              });
                          }
                          Main.activateWindow(win);
                      }
                  });
              }

              disable() {
                  if (this._id) {
                      global.display.disconnect(this._id);
                      this._id = null;
                  }
              }
          }
          EOF
        '';
        passthru.extensionUuid = "wl-clipboard-focus@projectinitiative.dev";
      };

      gnomeExtensionVisageHello = pkgs.runCommand "gnome-shell-extension-visage-hello" {
        passthru.extensionUuid = "visage-hello@projectinitiative.dev";
      } ''
        ext="$out/share/gnome-shell/extensions/visage-hello@projectinitiative.dev"
        mkdir -p "$ext"
        cat <<'EOF' > "$ext/metadata.json"
        {
          "uuid": "visage-hello@projectinitiative.dev",
          "name": "Visage Lock Screen Animation",
          "description": "Windows Hello style pulsing face-scan animation on the GNOME lock screen during Visage PAM verification.",
          "shell-version": ["48", "49", "50", "51"],
          "session-modes": ["user", "unlock-dialog"]
        }
        EOF
        cat <<'EOF' > "$ext/extension.js"
        import Clutter from 'gi://Clutter';
        import GLib from 'gi://GLib';
        import St from 'gi://St';
        import { AuthPrompt } from 'resource:///org/gnome/shell/gdm/authPrompt.js';
        import { UnlockDialog } from 'resource:///org/gnome/shell/ui/unlockDialog.js';
        import { Extension, InjectionManager } from 'resource:///org/gnome/shell/extensions/extension.js';

        export default class VisageHelloExtension extends Extension {
            enable() {
                this._inj = new InjectionManager();
                const stopPulse = (prompt) => {
                    const box = prompt._visageBadge;
                    if (!box)
                        return;
                    box._visageDone = true;
                    if (box._visagePulseId) {
                        GLib.source_remove(box._visagePulseId);
                        box._visagePulseId = 0;
                    }
                    box._visageIconRef?.remove_all_transitions();
                    box.visible = false;
                };
                const ensureBadge = (prompt) => {
                    if (prompt._visageBadge)
                        return prompt._visageBadge;
                    const icon = new St.Icon({
                        icon_name: 'face-smile-symbolic',
                        icon_size: 40,
                        style: 'color: #60a5fa;',
                    });
                    const box = new St.Bin({
                        child: icon,
                        x_align: Clutter.ActorAlign.CENTER,
                        style: 'padding: 12px; border-radius: 999px; background-color: rgba(96, 165, 250, 0.16); border: 2px solid rgba(96, 165, 250, 0.75); margin-bottom: 10px;',
                    });
                    box.set_pivot_point(0.5, 0.5);
                    box._visageIconRef = icon;
                    box._visagePulseId = 0;
                    box.connect('destroy', () => {
                        if (box._visagePulseId) {
                            GLib.source_remove(box._visagePulseId);
                            box._visagePulseId = 0;
                        }
                        prompt._visageBadge = null;
                        prompt._visageIcon = null;
                    });
                    prompt.insert_child_at_index(box, 0);
                    prompt._visageBadge = box;
                    prompt._visageIcon = icon;
                    return box;
                };
                const startPulse = (box) => {
                    if (box._visagePulseId) {
                        GLib.source_remove(box._visagePulseId);
                        box._visagePulseId = 0;
                    }
                    let dim = true;
                    const step = () => {
                        const icon = box._visageIconRef;
                        if (!icon || !box.visible || box._visageDone) {
                            box._visagePulseId = 0;
                            return GLib.SOURCE_REMOVE;
                        }
                        icon.ease({
                            opacity: dim ? 70 : 255,
                            duration: 420,
                            mode: Clutter.AnimationMode.EASE_IN_OUT_SINE,
                        });
                        box.style = dim
                            ? 'padding: 12px; border-radius: 999px; background-color: rgba(96, 165, 250, 0.08); border: 2px solid rgba(96, 165, 250, 0.35); margin-bottom: 10px;'
                            : 'padding: 12px; border-radius: 999px; background-color: rgba(96, 165, 250, 0.24); border: 2px solid rgba(96, 165, 250, 0.95); margin-bottom: 10px;';
                        dim = !dim;
                        return GLib.SOURCE_CONTINUE;
                    };
                    step();
                    box._visagePulseId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 450, step);
                };

                this._inj.overrideMethod(UnlockDialog.prototype, '_onReset', original => {
                    return function (authPrompt, beginRequest) {
                        if (this._activePage === this._clock) {
                            this._visageDeferredReset = true;
                            return;
                        }
                        original.apply(this, arguments);
                    };
                });

                this._inj.overrideMethod(UnlockDialog.prototype, '_showPrompt', original => {
                    return function (...args) {
                        original.apply(this, args);
                        if (this._visageDeferredReset) {
                            this._visageDeferredReset = false;
                            this._authPrompt?.reset();
                        }
                    };
                });

                this._inj.overrideMethod(AuthPrompt.prototype, 'begin', original => {
                    return function (...args) {
                        original.apply(this, args);
                        try {
                            const box = ensureBadge(this);
                            box._visageDone = false;
                            box.visible = true;
                            this._visageIcon.icon_name = 'face-smile-symbolic';
                            this._visageIcon.style = 'color: #60a5fa;';
                            this._visageIcon.opacity = 255;
                            startPulse(box);
                        } catch {}
                    };
                });

                this._inj.overrideMethod(AuthPrompt.prototype, 'setQuestion', original => {
                    return function (...args) {
                        original.apply(this, args);
                        try { stopPulse(this); } catch {}
                    };
                });

                this._inj.overrideMethod(AuthPrompt.prototype, 'verificationFailed', original => {
                    return function (...args) {
                        original.apply(this, args);
                        try { stopPulse(this); } catch {}
                    };
                });

                this._inj.overrideMethod(AuthPrompt.prototype, 'reset', original => {
                    return function (...args) {
                        try { stopPulse(this); } catch {}
                        original.apply(this, args);
                    };
                });
            }

            disable() {
                if (this._inj) {
                    this._inj.clear();
                    this._inj = null;
                }
            }
        }
        EOF
      '';
    in mkIf gnomeEnabled {
      enable = true;
      extensions = with pkgs.gnomeExtensions; [
        { package = appindicator; }
        { package = dash-to-dock; }
        { package = gnomeExtensionPotd; }
        { package = gnomeExtensionLockscreen; }
        { package = gnomeExtensionQuakeTerminal; }
        { package = gnomeExtensionWlClipboardFocus; }
        { package = gnomeExtensionVisageHello; }
        # Add { package = pop-shell; } if the tiling workflow is wanted.
      ];
    };

    # libcamera 0.7.0 on NixOS checks $XDG_CONFIG_HOME/libcamera/configuration.yaml
    # rather than /etc/libcamera/configuration.yaml (compiled sysconfdir is in /nix/store).
    xdg.configFile."libcamera/configuration.yaml" = mkIf (
      osConfig != null
      && (osConfig.hardware.surface-laptop-ultra.enable or false)
      && (osConfig.environment.etc ? "libcamera/configuration.yaml")
    ) {
      source = osConfig.environment.etc."libcamera/configuration.yaml".source;
    };

    dconf.settings = mkIf gnomeEnabled {
      "org/gnome/settings-daemon/plugins/power" = {
        # The in-mutter power plugin re-delivers the power-key event that
        # woke the machine (it sits in the evdev buffer while userspace is
        # frozen in s2idle). With action=suspend, every button wake was
        # followed by an automatic re-suspend ~6 s later (the "double
        # suspend" flap, observed 2026-12-10). interactive: the queued
        # press opens the power dialog instead; button wake from suspend
        # is unaffected (kernel/logind EINT path).
        power-button-action = "interactive";
      };
      "org/gnome/shell/extensions/dash-to-dock" = {
        background-opacity = inputs.home-manager.lib.hm.gvariant.mkDouble 0.8;
        dash-max-icon-size = inputs.home-manager.lib.hm.gvariant.mkUint32 48;
        dock-position = "BOTTOM";
      };
      "org/gnome/shell/extensions/potd" = {
        enable-bing = false;
        enable-wikimedia = false;
        enable-spotlight = true;
        changes-per-day = 1;
      };
      "org/gnome/shell/extensions/lockscreen-extension" = {
        hide-lockscreen-extension-button = true;
        blur-radius-1 = 0;
      };
    };

    programs.zsh.initContent = ''
      if [ ! -f "$HOME/.config/sops/age/keys.txt" ]; then
        mkdir -p "$HOME/.config/sops/age"
        ${pkgs.ssh-to-age}/bin/ssh-to-age -private-key "$HOME/.ssh/id_ed25519" > "$HOME/.config/sops/age/keys.txt"
      fi
      export SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"

      # # Check if the current session is a login shell
      # if [[ -o login ]]; then
      #     # Check if $ZELLIJ is not equal to 0
      #     if [[ -z "$ZELLIJ" || "$ZELLIJ" != "0" ]]; then
      #         # Run the command to attach to zellij
      #         zellij attach || zellij
      #     fi
      # fi

      garage-create-bucket() {
        if [ -z "$1" ]; then
          echo "Usage: garage-create-bucket <bucket-name>"
          return 1
        fi

        local bucket_name="$1"
        local rw_key_name="''${bucket_name}-rw"
        local ro_key_name="''${bucket_name}-ro"
        # The alias is defined as: kubectl --context=mc exec -n garage -c garage -it garage-0 -- /garage
        # Removing -it for scripting. Also, this assumes garage-0 is the correct pod.
        local -a garage_exec
        garage_exec=(kubectl --context=mc exec -n garage -c garage garage-0 -- /garage)

        echo "Creating bucket: $bucket_name"
        "''${garage_exec[@]}" bucket create "$bucket_name"

        echo "Creating read-write key: $rw_key_name. Saving to ''${bucket_name}-rw.key.txt"
        "''${garage_exec[@]}" key create "$rw_key_name" > "''${bucket_name}-rw.key.txt"

        echo "Granting read-write access to $bucket_name for key $rw_key_name"
        "''${garage_exec[@]}" bucket allow "$bucket_name" --key "$rw_key_name" --read --write

        echo "Creating read-only key: $ro_key_name. Saving to ''${bucket_name}-ro.key.txt"
        "''${garage_exec[@]}" key create "$ro_key_name" > "''${bucket_name}-ro.key.txt"

        echo "Granting read-only access to $bucket_name for key $ro_key_name"
        "''${garage_exec[@]}" bucket allow "$bucket_name" --key "$ro_key_name" --read

        echo "Bucket '$bucket_name' created with read-write key '$rw_key_name' and read-only key '$ro_key_name'."
        echo "Credentials have been saved to ''${bucket_name}-rw.key.txt and ''${bucket_name}-ro.key.txt in the current directory."
      }

      # Dev JuiceFS filesystem (separate from the cluster's juicefs-sc).
      # Credentials live in OpenBao at k8s/juicefs-dev/config (see
      # homelab docs/juicefs-dev.md); requires an active bao-auth session
      # (BAO_ADDR/BAO_TOKEN/BAO_NAMESPACE set by the session shell). Helpers
      # run in a subshell so the pulled creds never leak into the session env.
      juicefs-dev-env() {
        bao kv get -namespace="''${BAO_NAMESPACE:-production}" -mount=k8s -format=json juicefs-dev/config | jq -r '(.data.data // .data) | to_entries[] | "export \(.key | gsub("-"; "_") | ascii_upcase)=\(.value | @sh)"'
      }

      juicefs-dev-status() {
        ( eval "$(juicefs-dev-env)" && exec juicefs status "$METAURL" )
      }

      juicefs-dev-format() {
        (
          eval "$(juicefs-dev-env)" || return 1
          # Mirror bootstrap/base/juicefs-platform/job-format.yaml: RSA pem from
          # bao (k8s/juicefs-dev/pem, key "cert") + --encrypt-rsa-key, with
          # JFS_RSA_PASSPHRASE when the pem is passphrase-protected. JuiceFS CE
          # has no symmetric encryption (the job's --encrypt-key fallback is
          # dead code), so a missing pem is a hard error, never a silent
          # unencrypted format.
          local pemf
          pemf=$(mktemp "''${XDG_RUNTIME_DIR:-/tmp}/juicefs-dev-pem.XXXXXX")
          trap 'rm -f "$pemf"' EXIT
          if ! bao kv get -namespace="''${BAO_NAMESPACE:-production}" -mount=k8s -format=json juicefs-dev/pem | jq -er '(.data.data // .data).cert' > "$pemf"; then
            echo "juicefs-dev-format: no RSA key in OpenBao (k8s/juicefs-dev/pem, key 'cert') - refusing to format unencrypted." >&2
            return 1
          fi
          [ -n "''${PASSPHRASE:-}" ] && export JFS_RSA_PASSPHRASE="$PASSPHRASE"
          exec juicefs format --storage "$STORAGE" --bucket "$BUCKET" --access-key "$ACCESS_KEY" --secret-key "$SECRET_KEY" --encrypt-rsa-key "$pemf" "$METAURL" "$NAME"
        )
      }

      juicefs-dev-mount() {
        (
          eval "$(juicefs-dev-env)" || return 1
          # The RSA key lives in the meta engine, but if the pem is
          # passphrase-protected every client needs JFS_RSA_PASSPHRASE to parse
          # it (same env the format job sets).
          [ -n "''${PASSPHRASE:-}" ] && export JFS_RSA_PASSPHRASE="$PASSPHRASE"
          local mp="''${1:-''${JFS_DEV_MOUNTPOINT:-/mnt/juicefs-dev}}"
          mkdir -p "$mp"
          # Writeback is opt-in (JFS_WRITEBACK=1): staging absorbs bursts on local
      # disk but bit us when the copy source contained the staging dir itself
      # (feedback loop) — default is synchronous upload to garage.
      local wb=""; [ -n "''${JFS_WRITEBACK:-}" ] && wb="--writeback"
      ACCESS_KEY="$ACCESS_KEY" SECRET_KEY="$SECRET_KEY" exec juicefs mount $wb "$METAURL" "$mp"
        )
      }

      juicefs-dev-umount() {
        juicefs umount "''${1:-''${JFS_DEV_MOUNTPOINT:-/mnt/juicefs-dev}}"
      }

      # Scan + clean leaked objects (safe default; no deletes beyond leaks).
      juicefs-dev-gc() {
        ( eval "$(juicefs-dev-env)" && [ -n "''${PASSPHRASE:-}" ] && export JFS_RSA_PASSPHRASE="$PASSPHRASE" && exec juicefs gc "$METAURL" "$@" )
      }

      # Remove ALL trash immediately (ignores TrashDays retention) and leaked
      # objects: gc --delete cleans delayed-deleted files/slices. Use after
      # big deletions to return bucket/pool space (RISK-0044 pressure).
      juicefs-dev-trash-purge() {
        ( eval "$(juicefs-dev-env)" && [ -n "''${PASSPHRASE:-}" ] && export JFS_RSA_PASSPHRASE="$PASSPHRASE" && exec juicefs gc --delete "$METAURL" "$@" )
      }
    '';

    home = {

      # # remove warning
      # enableNixpkgsReleaseCheck = false;

      shellAliases = {
        garage = "kubectl --context=mc exec -n garage -c garage -it garage-0 -- /garage";
      };

      file = {
        # Add the directory creation to ensure it exists
        ".config/sops/age/.keep".text = "";
        # ".config/zellij/zellij".source = "${inputs.self}/homes/dotfiles/zellij/zellij";
        ".ssh/id_ed25519" = mkIf (cfg.includeSSH && sops != null) {
          source = config.lib.file.mkOutOfStoreSymlink sops.secrets.kylepzak_ssh_key.path;
        };
        ".config/helix/config.toml".source = "${inputs.self}/homes/dotfiles/helix/config.toml";
        ".config/helix/themes".source = "${inputs.self}/homes/dotfiles/helix/themes";
        # ".config/helix/languages.toml".source = helixLanguagesConfig;
        ".alacritty.toml".source = "${inputs.self}/homes/dotfiles/alacritty.toml";
        ".config/ghostty".source = "${inputs.self}/homes/dotfiles/ghostty";
        ".config/atuin/config.toml".source = "${inputs.self}/homes/dotfiles/atuin/config.toml";
        ".config/direnv/direnv.toml".source = "${inputs.self}/homes/dotfiles/direnv.toml";
        ".config/direnv/lib/devenv.sh".source = "${inputs.self}/homes/dotfiles/direnv/lib/devenv.sh";
        # ".config/opencode/tui.json".source = "${inputs.self}/homes/dotfiles/opencode/tui.json";
        # ".config/opencode/agents".source = "${inputs.self}/homes/dotfiles/opencode/agents";
      };
    };

  };

}
