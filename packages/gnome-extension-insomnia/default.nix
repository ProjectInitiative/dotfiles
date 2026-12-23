{ pkgs }:
pkgs.runCommand "gnome-shell-extension-insomnia" {
  passthru.extensionUuid = "insomnia@projectinitiative.dev";
} ''
  ext="$out/share/gnome-shell/extensions/insomnia@projectinitiative.dev"
  mkdir -p "$ext"

  cat > "$ext/metadata.json" <<'EOF'
{
  "uuid": "insomnia@projectinitiative.dev",
  "name": "Insomnia",
  "description": "Quick Settings toggle that inhibits idle, sleep, and handle-lid-switch via logind D-Bus FD (blanks screen & kbd backlight on lid close, auto-locks after 2 min, 5-min auto-release on battery, low-battery cutoff).",
  "shell-version": ["47", "48", "49", "50"],
  "session-modes": ["user", "unlock-dialog"],
  "version": 4
}
EOF

  cat > "$ext/extension.js" <<'EOF'
import GObject from 'gi://GObject';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {QuickToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const LOW_BATTERY_PCT = 15;
const BATTERY_GRACE_SECS = 5 * 60; // 5 min on battery by default
const LID_LOCK_SECS = 2 * 60;      // lock screen 2 min after lid close while awake
const UPOWER_DISCHARGING = 2;
const INHIBIT_WHAT = 'idle:sleep:handle-lid-switch';

const InsomniaToggle = GObject.registerClass(
class InsomniaToggle extends QuickToggle {
    _init() {
        super._init({
            title: 'Insomnia',
            subtitle: 'Keep awake',
            iconName: 'display-brightness-symbolic',
            toggleMode: true,
        });
    }
});

const InsomniaIndicator = GObject.registerClass(
class InsomniaIndicator extends SystemIndicator {
    _init() {
        super._init();

        this._indicator = this._addIndicator();
        this._indicator.iconName = 'display-brightness-symbolic';
        this._indicator.visible = false;

        this._toggle = new InsomniaToggle();
        this.quickSettingsItems.push(this._toggle);

        this._inhibitorFd = -1;
        this._inhibitPending = false;
        this._batteryDeadline = 0; // monotonic us when on battery, 0 when on AC
        this._tickId = 0;
        this._lidBlanked = false;
        this._savedKbdBrightness = null;
        this._lidLockId = 0;

        this._toggleSigId = this._toggle.connect('notify::checked', () => {
            if (this._toggle.checked)
                this._acquireInhibitor();
            else
                this._releaseInhibitor('Keep awake');
        });

        this._upowerProxy = null;
        this._upowerSigId = 0;
        this._loginProxy = null;
        this._loginSigId = 0;
        this._setupBatteryWatch();
        this._setupLidWatch();
    }

    _setupBatteryWatch() {
        Gio.DBusProxy.new(
            Gio.DBus.system,
            Gio.DBusProxyFlags.NONE,
            null,
            'org.freedesktop.UPower',
            '/org/freedesktop/UPower/devices/DisplayDevice',
            'org.freedesktop.UPower.Device',
            null,
            (obj, res) => {
                try {
                    this._upowerProxy = Gio.DBusProxy.new_finish(res);
                    this._upowerSigId = this._upowerProxy.connect(
                        'g-properties-changed',
                        () => this._checkBattery()
                    );
                } catch (e) {
                    console.warn('[insomnia] UPower watch unavailable: ' + e.message);
                }
            }
        );
    }

    _setupLidWatch() {
        Gio.DBusProxy.new(
            Gio.DBus.system,
            Gio.DBusProxyFlags.NONE,
            null,
            'org.freedesktop.login1',
            '/org/freedesktop/login1',
            'org.freedesktop.login1.Manager',
            null,
            (obj, res) => {
                try {
                    this._loginProxy = Gio.DBusProxy.new_finish(res);
                    this._loginSigId = this._loginProxy.connect(
                        'g-properties-changed',
                        () => this._onLidChanged()
                    );
                } catch (e) {
                    console.warn('[insomnia] login1 LidClosed watch unavailable: ' + e.message);
                }
            }
        );
    }

    _setPowerSaveMode(mode) {
        Gio.DBus.session.call(
            'org.gnome.Mutter.DisplayConfig',
            '/org/gnome/Mutter/DisplayConfig',
            'org.freedesktop.DBus.Properties',
            'Set',
            new GLib.Variant('(ssv)', [
                'org.gnome.Mutter.DisplayConfig',
                'PowerSaveMode',
                new GLib.Variant('i', mode),
            ]),
            null,
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            null
        );
    }

    _setKbdBrightness(val) {
        Gio.DBus.system.call(
            'org.freedesktop.UPower',
            '/org/freedesktop/UPower/KbdBacklight',
            'org.freedesktop.UPower.KbdBacklight',
            'SetBrightness',
            new GLib.Variant('(i)', [val]),
            null,
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            null
        );
    }

    _lockScreen() {
        Gio.DBus.session.call(
            'org.gnome.ScreenSaver',
            '/org/gnome/ScreenSaver',
            'org.gnome.ScreenSaver',
            'Lock',
            null,
            null,
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            null
        );
    }

    _cancelLidLock() {
        if (this._lidLockId) {
            GLib.source_remove(this._lidLockId);
            this._lidLockId = 0;
        }
    }

    _blankForLid() {
        if (this._lidBlanked)
            return;
        this._lidBlanked = true;
        this._setPowerSaveMode(1);
        this._cancelLidLock();
        this._lidLockId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, LID_LOCK_SECS, () => {
            this._lidLockId = 0;
            if (this._lidBlanked) {
                console.log('[insomnia] Lid closed timeout reached — locking screen');
                this._lockScreen();
            }
            return GLib.SOURCE_REMOVE;
        });
        Gio.DBus.system.call(
            'org.freedesktop.UPower',
            '/org/freedesktop/UPower/KbdBacklight',
            'org.freedesktop.UPower.KbdBacklight',
            'GetBrightness',
            null,
            new GLib.VariantType('(i)'),
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            (conn, res) => {
                try {
                    const reply = conn.call_finish(res);
                    const cur = reply.get_child_value(0).get_int32();
                    if (this._lidBlanked) {
                        this._savedKbdBrightness = cur;
                        if (cur > 0)
                            this._setKbdBrightness(0);
                    }
                } catch (e) {
                    console.warn('[insomnia] KbdBacklight GetBrightness failed: ' + e.message);
                }
            }
        );
    }

    _unblankForLid() {
        this._cancelLidLock();
        if (!this._lidBlanked)
            return;
        this._lidBlanked = false;
        this._setPowerSaveMode(0);
        if (this._savedKbdBrightness !== null && this._savedKbdBrightness > 0)
            this._setKbdBrightness(this._savedKbdBrightness);
        this._savedKbdBrightness = null;
    }

    _onLidChanged() {
        if (!this._loginProxy)
            return;
        const closedVar = this._loginProxy.get_cached_property('LidClosed');
        if (!closedVar)
            return;
        const closed = closedVar.get_boolean();
        if (closed && this._inhibitorFd >= 0)
            this._blankForLid();
        else if (!closed)
            this._unblankForLid();
    }

    _batteryState() {
        if (!this._upowerProxy)
            return {discharging: false, pct: 100};
        const pctVar = this._upowerProxy.get_cached_property('Percentage');
        const stateVar = this._upowerProxy.get_cached_property('State');
        return {
            discharging: stateVar ? stateVar.get_uint32() === UPOWER_DISCHARGING : false,
            pct: pctVar ? pctVar.get_double() : 100,
        };
    }

    _startTimer() {
        if (this._tickId)
            return;
        this._tickId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 15, () => {
            this._checkBattery();
            return this._inhibitorFd >= 0 ? GLib.SOURCE_CONTINUE : GLib.SOURCE_REMOVE;
        });
    }

    _stopTimer() {
        if (this._tickId) {
            GLib.source_remove(this._tickId);
            this._tickId = 0;
        }
        this._batteryDeadline = 0;
    }

    _checkBattery() {
        if (this._inhibitorFd < 0)
            return;
        const {discharging, pct} = this._batteryState();
        if (!discharging) {
            this._batteryDeadline = 0;
            this._toggle.subtitle = 'On AC (awake)';
            return;
        }
        if (pct > 0 && pct <= LOW_BATTERY_PCT) {
            console.log('[insomnia] Battery ' + pct.toFixed(0) + '% discharging — releasing inhibitor');
            this._releaseInhibitor('Low bat (' + pct.toFixed(0) + '%)');
            if (this._toggle.checked)
                this._toggle.checked = false;
            return;
        }
        const now = GLib.get_monotonic_time();
        if (this._batteryDeadline === 0)
            this._batteryDeadline = now + BATTERY_GRACE_SECS * 1_000_000;
        const remSecs = Math.ceil((this._batteryDeadline - now) / 1_000_000);
        if (remSecs <= 0) {
            console.log('[insomnia] Battery grace timer expired — releasing inhibitor');
            this._releaseInhibitor('Timer ended');
            if (this._toggle.checked)
                this._toggle.checked = false;
            return;
        }
        const remMins = Math.ceil(remSecs / 60);
        this._toggle.subtitle = 'Battery (' + remMins + 'm left)';
    }

    _acquireInhibitor() {
        if (this._inhibitorFd >= 0 || this._inhibitPending)
            return;
        this._inhibitPending = true;
        this._toggle.subtitle = 'Enabling…';

        Gio.DBus.system.call_with_unix_fd_list(
            'org.freedesktop.login1',
            '/org/freedesktop/login1',
            'org.freedesktop.login1.Manager',
            'Inhibit',
            new GLib.Variant('(ssss)', [
                INHIBIT_WHAT,
                'Insomnia',
                'User toggled keep-awake (incl. lid close)',
                'block',
            ]),
            new GLib.VariantType('(h)'),
            Gio.DBusCallFlags.NONE,
            -1,
            null,
            null,
            (conn, res) => {
                this._inhibitPending = false;
                try {
                    const [reply, fdList] = conn.call_with_unix_fd_list_finish(res);
                    const idx = reply.get_child_value(0).get_handle();
                    const fd = fdList.get(idx);
                    if (!this._toggle.checked) {
                        new Gio.UnixInputStream({fd, close_fd: true}).close(null);
                        return;
                    }
                    this._inhibitorFd = fd;
                    this._batteryDeadline = 0;
                    this._indicator.visible = true;
                    this._checkBattery();
                    this._onLidChanged();
                    this._startTimer();
                } catch (e) {
                    console.error('[insomnia] Inhibit failed: ' + e.message);
                    this._indicator.visible = false;
                    this._toggle.subtitle = 'Failed';
                    if (this._toggle.checked)
                        this._toggle.checked = false;
                }
            }
        );
    }

    _releaseInhibitor(subtitle = 'Keep awake') {
        this._stopTimer();
        this._unblankForLid();
        if (this._inhibitorFd >= 0) {
            try {
                new Gio.UnixInputStream({fd: this._inhibitorFd, close_fd: true}).close(null);
            } catch (e) {
                console.warn('[insomnia] Error closing inhibitor fd: ' + e.message);
            }
            this._inhibitorFd = -1;
        }
        this._indicator.visible = false;
        this._toggle.subtitle = subtitle;
    }

    destroy() {
        this._releaseInhibitor('Keep awake');
        if (this._upowerProxy && this._upowerSigId) {
            this._upowerProxy.disconnect(this._upowerSigId);
            this._upowerSigId = 0;
        }
        if (this._loginProxy && this._loginSigId) {
            this._loginProxy.disconnect(this._loginSigId);
            this._loginSigId = 0;
        }
        if (this._toggleSigId) {
            this._toggle.disconnect(this._toggleSigId);
            this._toggleSigId = 0;
        }
        this._toggle.destroy();
        super.destroy();
    }
});

export default class InsomniaExtension extends Extension {
    enable() {
        this._indicator = new InsomniaIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        this._indicator?.destroy();
        this._indicator = null;
    }
}
EOF
''
