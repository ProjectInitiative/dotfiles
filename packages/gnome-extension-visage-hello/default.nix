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
    "description": "Face ID style vector scan animation on the GNOME lock and login screens during Visage PAM verification.",
    "shell-version": ["48", "49", "50", "51"],
    "session-modes": ["user", "unlock-dialog", "gdm"]
  }
  EOF
  cat <<'EOF' > "$ext/extension.js"
  import Cairo from 'gi://cairo';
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
          const stopPulse = (prompt) => {
              const area = prompt._visageBadge;
              if (!area)
                  return;
              area._visageDone = true;
              if (area._visagePulseId) {
                  GLib.source_remove(area._visagePulseId);
                  area._visagePulseId = 0;
              }
              area.visible = false;
          };
          const ensureBadge = (prompt) => {
              if (prompt._visageBadge)
                  return prompt._visageBadge;
              const area = new St.DrawingArea({
                  width: 84,
                  height: 84,
                  x_align: Clutter.ActorAlign.CENTER,
                  style: 'margin-bottom: 12px;',
              });
              area._visageStartUs = GLib.get_monotonic_time();
              area._visagePulseId = 0;
              area._visageState = 'scanning';
              area.connect('repaint', () => {
                  const cr = area.get_context();
                  const [w, h] = area.get_surface_size();
                  const cx = w / 2;
                  const cy = h / 2;
                  const t = (GLib.get_monotonic_time() - area._visageStartUs) / 1e6;

                  cr.setOperator(Cairo.Operator.CLEAR);
                  cr.paint();
                  cr.setOperator(Cairo.Operator.OVER);
                  cr.setLineCap(Cairo.LineCap.ROUND);
                  cr.setLineJoin(Cairo.LineJoin.ROUND);

                  const ok = area._visageState === 'ok';
                  const r = ok ? 0.20 : 0.38;
                  const g = ok ? 0.83 : 0.65;
                  const b = ok ? 0.60 : 0.98;
                  const breathe = 0.5 + 0.5 * Math.sin(t * 3.0);

                  cr.setSourceRGBA(r, g, b, 0.10 + 0.06 * breathe);
                  cr.arc(cx, cy, 38, 0, Math.PI * 2);
                  cr.fill();

                  cr.setLineWidth(2.0);
                  cr.setSourceRGBA(r, g, b, 0.22);
                  cr.arc(cx, cy, 37, 0, Math.PI * 2);
                  cr.stroke();

                  const a0 = t * 2.6;
                  cr.setLineWidth(2.6);
                  cr.setSourceRGBA(r, g, b, 0.95);
                  cr.arc(cx, cy, 37, a0, a0 + Math.PI * 0.65);
                  cr.stroke();

                  if (ok) {
                      cr.setLineWidth(3.4);
                      cr.setSourceRGBA(r, g, b, 1.0);
                      cr.moveTo(cx - 11, cy + 1);
                      cr.lineTo(cx - 3, cy + 9);
                      cr.lineTo(cx + 12, cy - 8);
                      cr.stroke();
                      cr.$dispose();
                      return;
                  }

                  const pad = 16 + 1.5 * Math.sin(t * 2.5);
                  const arm = 7;
                  cr.setLineWidth(2.2);
                  cr.setSourceRGBA(r, g, b, 0.85);
                  for (const [sx, sy] of [[-1, -1], [1, -1], [1, 1], [-1, 1]]) {
                      const x = cx + sx * pad;
                      const y = cy + sy * pad;
                      cr.moveTo(x - sx * arm, y);
                      cr.lineTo(x, y);
                      cr.lineTo(x, y - sy * arm);
                      cr.stroke();
                  }

                  cr.setLineWidth(2.0);
                  cr.setSourceRGBA(0.92, 0.96, 1.0, 0.88);
                  cr.moveTo(cx - 6, cy - 6);
                  cr.lineTo(cx - 6, cy - 2);
                  cr.moveTo(cx + 6, cy - 6);
                  cr.lineTo(cx + 6, cy - 2);
                  cr.stroke();
                  cr.moveTo(cx, cy - 4);
                  cr.lineTo(cx, cy + 3);
                  cr.lineTo(cx - 2.5, cy + 3.5);
                  cr.stroke();
                  cr.arc(cx, cy + 3.5, 7, 0.25 * Math.PI, 0.75 * Math.PI);
                  cr.stroke();

                  const scanY = cy + 14 * Math.sin(t * 3.4);
                  const grad = new Cairo.LinearGradient(cx - 16, scanY, cx + 16, scanY);
                  grad.addColorStopRGBA(0.0, r, g, b, 0.0);
                  grad.addColorStopRGBA(0.5, 0.75, 0.88, 1.0, 0.95);
                  grad.addColorStopRGBA(1.0, r, g, b, 0.0);
                  cr.setSource(grad);
                  cr.setLineWidth(2.2);
                  cr.moveTo(cx - 15, scanY);
                  cr.lineTo(cx + 15, scanY);
                  cr.stroke();

                  cr.$dispose();
              });
              area.connect('destroy', () => {
                  if (area._visagePulseId) {
                      GLib.source_remove(area._visagePulseId);
                      area._visagePulseId = 0;
                  }
                  prompt._visageBadge = null;
              });
              prompt.insert_child_at_index(area, 0);
              prompt._visageBadge = area;
              return area;
          };
          const startPulse = (area) => {
              if (area._visagePulseId) {
                  GLib.source_remove(area._visagePulseId);
                  area._visagePulseId = 0;
              }
              area._visageStartUs = GLib.get_monotonic_time();
              area._visageState = 'scanning';
              area.queue_repaint();
              area._visagePulseId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 16, () => {
                  if (!area.visible || area._visageDone) {
                      area._visagePulseId = 0;
                      return GLib.SOURCE_REMOVE;
                  }
                  area.queue_repaint();
                  return GLib.SOURCE_CONTINUE;
              });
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
                      const area = ensureBadge(this);
                      area._visageDone = false;
                      area.visible = true;
                      startPulse(area);
                  } catch {}
              };
          });

          this._inj.overrideMethod(AuthPrompt.prototype, 'finish', original => {
              return function (...args) {
                  try {
                      if (this._visageBadge && this._visageBadge.visible) {
                          this._visageBadge._visageState = 'ok';
                          this._visageBadge.queue_repaint();
                      }
                  } catch {}
                  original.apply(this, args);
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
''
