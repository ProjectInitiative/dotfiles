{ pkgs, ... }:
pkgs.runCommand "gnome-shell-extension-visage-hello" {
  passthru.extensionUuid = "visage-hello@projectinitiative.dev";
} ''
  ext="$out/share/gnome-shell/extensions/visage-hello@projectinitiative.dev"
  mkdir -p "$ext"
  cat <<'EOF' > "$ext/metadata.json"
  {
    "uuid": "visage-hello@projectinitiative.dev",
    "name": "Visage Lock Screen Animation",
    "description": "Hardware-accelerated Clutter face-scan animation on the GNOME lock screen during Visage PAM verification.",
    "shell-version": ["48", "49", "50", "51"],
    "session-modes": ["user", "unlock-dialog", "gdm"]
  }
  EOF
  cat <<'EOF' > "$ext/extension.js"
  import Clutter from 'gi://Clutter';
  import GLib from 'gi://GLib';
  import St from 'gi://St';
  import * as Main from 'resource:///org/gnome/shell/ui/main.js';
  import { AuthPrompt } from 'resource:///org/gnome/shell/gdm/authPrompt.js';
  import { UnlockDialog } from 'resource:///org/gnome/shell/ui/unlockDialog.js';
  import { Extension, InjectionManager } from 'resource:///org/gnome/shell/extensions/extension.js';

  export default class VisageHelloExtension extends Extension {
      enable() {
          this._inj = new InjectionManager();

          const stopScan = (prompt) => {
              const wrap = prompt._visageBadge;
              if (!wrap)
                  return;
              wrap._visageDone = true;
              if (wrap._visagePulseId) {
                  GLib.source_remove(wrap._visagePulseId);
                  wrap._visagePulseId = 0;
              }
              wrap._visageBar?.remove_all_transitions();
              wrap._visageRing?.remove_all_transitions();
              wrap.visible = false;
          };

          const ensureBadge = (prompt) => {
              if (prompt._visageBadge)
                  return prompt._visageBadge;

              const wrap = new St.Widget({
                  width: 88,
                  height: 88,
                  x_align: Clutter.ActorAlign.CENTER,
                  style: 'margin-bottom: 12px;',
              });

              const ring = new St.Bin({
                  width: 76,
                  height: 76,
                  x: 6,
                  y: 6,
                  style: 'border-radius: 999px; background-color: rgba(96, 165, 250, 0.14); border: 2px solid rgba(96, 165, 250, 0.85);',
              });
              ring.set_pivot_point(0.5, 0.5);
              wrap.add_child(ring);

              const icon = new St.Icon({
                  icon_name: 'avatar-default-symbolic',
                  icon_size: 38,
                  style: 'color: rgba(226, 238, 255, 0.92);',
                  x: 25,
                  y: 25,
              });
              wrap.add_child(icon);

              const bar = new St.Widget({
                  width: 52,
                  height: 3,
                  x: 18,
                  y: 22,
                  style: 'border-radius: 2px; background-color: rgba(147, 197, 253, 0.95);',
              });
              wrap.add_child(bar);

              wrap._visageRing = ring;
              wrap._visageIcon = icon;
              wrap._visageBar = bar;
              wrap._visagePulseId = 0;

              wrap.connect('destroy', () => {
                  if (wrap._visagePulseId) {
                      GLib.source_remove(wrap._visagePulseId);
                      wrap._visagePulseId = 0;
                  }
                  prompt._visageBadge = null;
              });

              prompt.insert_child_at_index(wrap, 0);
              prompt._visageBadge = wrap;
              return wrap;
          };

          const startScan = (wrap) => {
              if (wrap._visagePulseId) {
                  GLib.source_remove(wrap._visagePulseId);
                  wrap._visagePulseId = 0;
              }
              wrap._visageRing.style = 'border-radius: 999px; background-color: rgba(96, 165, 250, 0.14); border: 2px solid rgba(96, 165, 250, 0.85);';
              wrap._visageIcon.icon_name = 'avatar-default-symbolic';
              wrap._visageIcon.style = 'color: rgba(226, 238, 255, 0.92);';
              wrap._visageBar.visible = true;
              wrap._visageBar.translation_y = 0;
              wrap._visageRing.scale_x = 1.0;
              wrap._visageRing.scale_y = 1.0;

              let down = true;
              const tick = () => {
                  if (!wrap.visible || wrap._visageDone) {
                      wrap._visagePulseId = 0;
                      return GLib.SOURCE_REMOVE;
                  }
                  wrap._visageBar.ease({
                      translation_y: down ? 42 : 0,
                      duration: 600,
                      mode: Clutter.AnimationMode.EASE_IN_OUT_SINE,
                  });
                  wrap._visageRing.ease({
                      scale_x: down ? 1.06 : 0.97,
                      scale_y: down ? 1.06 : 0.97,
                      opacity: down ? 255 : 170,
                      duration: 600,
                      mode: Clutter.AnimationMode.EASE_IN_OUT_SINE,
                  });
                  down = !down;
                  return GLib.SOURCE_CONTINUE;
              };
              tick();
              wrap._visagePulseId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 620, tick);
          };

          if (Main.sessionMode.currentMode !== 'gdm') {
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
          }

          this._inj.overrideMethod(AuthPrompt.prototype, 'begin', original => {
              return function (...args) {
                  original.apply(this, args);
                  try {
                      const wrap = ensureBadge(this);
                      wrap._visageDone = false;
                      wrap.visible = true;
                      startScan(wrap);
                  } catch {}
              };
          });

          this._inj.overrideMethod(AuthPrompt.prototype, 'finish', original => {
              return function (...args) {
                  try {
                      const wrap = this._visageBadge;
                      if (wrap && wrap.visible) {
                          wrap._visageDone = true;
                          wrap._visageBar.visible = false;
                          wrap._visageRing.style = 'border-radius: 999px; background-color: rgba(52, 211, 153, 0.22); border: 2px solid rgba(52, 211, 153, 0.95);';
                          wrap._visageIcon.icon_name = 'object-select-symbolic';
                          wrap._visageIcon.style = 'color: #34d399;';
                      }
                  } catch {}
                  original.apply(this, args);
              };
          });

          this._inj.overrideMethod(AuthPrompt.prototype, 'setQuestion', original => {
              return function (...args) {
                  original.apply(this, args);
                  try { stopScan(this); } catch {}
              };
          });

          this._inj.overrideMethod(AuthPrompt.prototype, 'verificationFailed', original => {
              return function (...args) {
                  original.apply(this, args);
                  try { stopScan(this); } catch {}
              };
          });

          this._inj.overrideMethod(AuthPrompt.prototype, 'reset', original => {
              return function (...args) {
                  try { stopScan(this); } catch {}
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
''
