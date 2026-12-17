{
  pkgs,
  lib ? pkgs.lib,
  ...
}:
pkgs.stdenvNoCC.mkDerivation {
  pname = "gnome-shell-extension-potd";
  version = "unstable-2026-12-14";
  src = pkgs.fetchFromGitHub {
    owner = "dmachard";
    repo = "gnome-extension-potd";
    rev = "main";
    hash = "sha256-I00zXSwuPYbYnFxrc1Dts+jT7qKyLEAw9sq7v1kIDJA=";
  };
  nativeBuildInputs = [
    pkgs.glib
    pkgs.python3
  ];
  postPatch = ''
    python3 -c '
    import json
    with open("metadata.json") as f: d = json.load(f)
    d["session-modes"] = ["user", "unlock-dialog", "gdm"]
    with open("metadata.json", "w") as f: json.dump(d, f, indent=2)
    '
    substituteInPlace extension.js \
      --replace-fail "this._lastSuccessKey = null;" \
        "this._lastSuccessKey = null;
        if (Main.sessionMode.currentMode === 'gdm') {
            const _sharedDir = '/var/cache/potd';
            const _sharedState = _sharedDir + '/potd-last-state.json';
            const _sharedWall = _sharedDir + '/wallpaper.jpg';
            if (GLib.file_test(_sharedWall, GLib.FileTest.EXISTS)) {
                const _uri = 'file://' + _sharedWall;
                this._bgSettings.set_string('picture-options', 'zoom');
                this._bgSettings.set_string('picture-uri', _uri);
                this._bgSettings.set_string('picture-uri-dark', _uri);
                if (Main.screenShield?._lockDialogGroup) {
                    Main.screenShield._lockDialogGroup.style =
                        \"background-image: url('\" + _uri + \"'); background-size: cover; background-position: center;\";
                }
            }
            if (GLib.file_test(_sharedState, GLib.FileTest.EXISTS)) {
                try {
                    const [, _raw] = GLib.file_get_contents(_sharedState);
                    const _saved = JSON.parse(new TextDecoder().decode(_raw));
                    if (_saved?.metadata) {
                        this._lastMetadata = _saved.metadata;
                        let _tries = 0;
                        this._gdmTimerId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 150, () => {
                            _tries++;
                            if (Main.screenShield?._lockDialogGroup && GLib.file_test(_sharedWall, GLib.FileTest.EXISTS)) {
                                Main.screenShield._lockDialogGroup.style =
                                    \"background-image: url('file://\" + _sharedWall + \"'); background-size: cover; background-position: center;\";
                            }
                            if (Main.screenShield?._dialog && this._overlay && this._lastMetadata) {
                                this._overlay.show(this._lastMetadata);
                                this._gdmTimerId = 0;
                                return GLib.SOURCE_REMOVE;
                            }
                            if (_tries >= 20) {
                                this._gdmTimerId = 0;
                                return GLib.SOURCE_REMOVE;
                            }
                            return GLib.SOURCE_CONTINUE;
                        });
                    }
                } catch {}
            }
            return;
        }" \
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
        "if (this._gdmTimerId) {
            GLib.source_remove(this._gdmTimerId);
            this._gdmTimerId = 0;
        }
        if (this._sessionModeId) {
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
            if (this._lastMetadata) {
                this._overlay?.show(this._lastMetadata);
                try {
                    if (GLib.file_test('/var/cache/potd', GLib.FileTest.IS_DIR) &&
                        !GLib.file_test('/var/cache/potd/potd-last-state.json', GLib.FileTest.EXISTS)) {
                        GLib.file_set_contents('/var/cache/potd/potd-last-state.json',
                            JSON.stringify({ sliceKey, metadata: this._lastMetadata }));
                        GLib.chmod('/var/cache/potd/potd-last-state.json', 0o644);
                        const _curUri = this._bgSettings?.get_string('picture-uri') || \"\";
                        if (_curUri.startsWith('file://')) {
                            const _srcPath = decodeURIComponent(_curUri.slice(7));
                            if (GLib.file_test(_srcPath, GLib.FileTest.EXISTS)) {
                                Gio.File.new_for_path(_srcPath).copy(
                                    Gio.File.new_for_path('/var/cache/potd/wallpaper.jpg'),
                                    Gio.FileCopyFlags.OVERWRITE, null, null);
                                GLib.chmod('/var/cache/potd/wallpaper.jpg', 0o644);
                            }
                        }
                    }
                } catch {}
            }
            return;
        }
        if (false)" \
      --replace-fail "this._lastSuccessKey = sliceKey;" \
        "this._lastSuccessKey = sliceKey;
        this._lastMetadata = metadata;
        try {
            GLib.mkdir_with_parents(GLib.get_user_cache_dir(), 0o755);
            const _payload = JSON.stringify({ sliceKey, metadata });
            GLib.file_set_contents(_cacheFile, _payload);
            if (GLib.file_test('/var/cache/potd', GLib.FileTest.IS_DIR)) {
                GLib.file_set_contents('/var/cache/potd/potd-last-state.json', _payload);
                GLib.chmod('/var/cache/potd/potd-last-state.json', 0o644);
            }
        } catch {}" \
      --replace-fail "this._bgSettings.set_string('picture-uri-dark', uri);" \
        "this._bgSettings.set_string('picture-uri-dark', uri);
            try {
                if (GLib.file_test('/var/cache/potd', GLib.FileTest.IS_DIR)) {
                    Gio.File.new_for_path(destPath).copy(
                        Gio.File.new_for_path('/var/cache/potd/wallpaper.jpg'),
                        Gio.FileCopyFlags.OVERWRITE, null, null);
                    GLib.chmod('/var/cache/potd/wallpaper.jpg', 0o644);
                }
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

            const isShieldOrGdm = Main.sessionMode.currentMode === 'unlock-dialog' ||
                Main.sessionMode.currentMode === 'gdm';
            const lockDialog = isShieldOrGdm ? Main.screenShield?._dialog : null;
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
                (lockDialog ? 0 : (monitor?.x ?? 0)) + BOX_MARGIN,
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
    runHook preInstall
    ext="$out/share/gnome-shell/extensions/potd@dmachard.dev"
    mkdir -p "$ext"
    cp -r . "$ext/"
    glib-compile-schemas "$ext/schemas"
    runHook postInstall
  '';
  passthru.extensionUuid = "potd@dmachard.dev";
}
