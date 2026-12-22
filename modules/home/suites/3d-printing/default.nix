{
  options,
  config,
  pkgs,
  lib,
  namespace,
  inputs,
  osConfig ? { },
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.suites."3d-printing";

  # null-guard for standalone-HM (container) contexts
  isGraphical = if osConfig != null then osConfig.${namespace}.isGraphical else false;

  system = pkgs.stdenv.hostPlatform.system;

  # nixpkgs 26.05 still ships OrcaSlicer 2.3.2. That version is in the known
  # Bambu firmware 01.04 handshake regression range (2.3.2–2.4.2) and predates
  # the orca_plugins/ plugin directory. Use 2.5.3 from the unstable pin.
  orcaSlicerBase = inputs.unstable.legacyPackages.${system}.orca-slicer;

  # Runtime wrapper instead of `.override { withNvidiaGLWorkaround = true; }`:
  # the package override changes preFixup and forces a full OrcaSlicer source
  # rebuild (the base 2.5.3 build is cached). Same env vars nixpkgs' option sets.
  orcaSlicerPackage =
    if cfg.orcaSlicer.nvidiaGLWorkaround then
      pkgs.runCommand "orca-slicer-${orcaSlicerBase.version}-nvidia-gl"
        {
          nativeBuildInputs = [ pkgs.makeWrapper ];
        }
        ''
          mkdir -p "$out/bin"
          for entry in ${orcaSlicerBase}/*; do
            name="$(basename "$entry")"
            if [ "$name" = "bin" ]; then
              continue
            fi
            ln -s "$entry" "$out/$name"
          done
          for entry in ${orcaSlicerBase}/bin/*; do
            name="$(basename "$entry")"
            if [ "$name" = "orca-slicer" ]; then
              continue
            fi
            ln -s "$entry" "$out/bin/$name"
          done
          makeWrapper ${orcaSlicerBase}/bin/orca-slicer "$out/bin/orca-slicer" \
            --set __GLX_VENDOR_LIBRARY_NAME mesa \
            --set __EGL_VENDOR_LIBRARY_FILENAMES /run/opengl-driver/share/glvnd/egl_vendor.d/50_mesa.json \
            --set MESA_LOADER_DRIVER_OVERRIDE zink \
            --set GALLIUM_DRIVER zink \
            --set WEBKIT_DISABLE_DMABUF_RENDERER 1
        ''
    else
      orcaSlicerBase;

  # persano/bamboo-network-plugin — latest release zip, pinned by hash.
  bambooNetworkPluginVersion = "0.2.82";
  bambooNetworkPluginSrc = pkgs.fetchurl {
    url = "https://github.com/persano/bamboo-network-plugin/releases/download/v${bambooNetworkPluginVersion}/bamboo_network_plugin.zip";
    hash = "sha256-MU/L1mibEca2gtCimbjQpHtEdt+Vvoye7wSFgBT5ACs=";
  };

  pluginBinDir =
    if pkgs.stdenv.hostPlatform.isAarch64 then
      "linux_arm64"
    else if pkgs.stdenv.hostPlatform.isx86_64 then
      "linux_x64"
    else
      throw "persano/bamboo-network-plugin: unsupported platform ${system}";

  bambooNetworkPlugin =
    pkgs.runCommand "bamboo-network-plugin-${bambooNetworkPluginVersion}"
      {
        nativeBuildInputs = [ pkgs.unzip ];
      }
      ''
        mkdir -p "$out"
        unzip -q ${bambooNetworkPluginSrc} -d "$out"

        # The release zip bundles every OS/arch. Keep only this host's native
        # libraries (the plugin installer copies from bin/<os>_<arch>/ into
        # ~/.config/OrcaSlicer/plugins/).
        find "$out/bin" -mindepth 1 -maxdepth 1 -type d ! -name '${pluginBinDir}' -exec rm -rf {} +
      '';

  # Optional Bambu Studio toggle. On x86_64 the repo overlay provides the
  # prebuilt AppImage; on aarch64 nixpkgs 26.05 has a native source build
  # (heavy, uncached). The x86_64 AppImage path via FEX currently fails in
  # the Nix sandbox (x86_64 builder bash: Exec format error), so keep the
  # native package as the aarch64 fallback.
  bambuStudioPackage =
    if pkgs.stdenv.hostPlatform.isx86_64 then
      pkgs.bambu-studio
    else
      inputs.nixpkgs.legacyPackages.${system}.bambu-studio;
in
{
  options.${namespace}.suites."3d-printing" = with types; {
    enable = mkBoolOpt false "Whether or not to enable the 3D printing suite.";

    orcaSlicer.enable = mkBoolOpt true "Install OrcaSlicer 2.5.x (orca_plugins support).";

    orcaSlicer.nvidiaGLWorkaround = mkBoolOpt false "Force Mesa/zink GL and disable WebKit DMA-BUF rendering for NVIDIA proprietary GL (fixes graphical glitches).";

    freecad.enable = mkBoolOpt true "Install FreeCAD for CAD modeling.";

    preview.enable = mkBoolOpt true "Install f3d for fast 3D model previews.";

    ftpTools.enable = mkBoolOpt true "Install curl and lftp for FTPS uploads to port 990.";

    mqttTools.enable = mkBoolOpt true "Install mosquitto CLI tools for MQTT debugging on port 8883.";

    bambooNetworkPlugin.enable = mkBoolOpt true "Install persano's Bamboo Network Plugin (open-source open-bamboo-networking) into OrcaSlicer's orca_plugins directory and its native libraries into plugins/.";

    bambuStudio.enable = mkBoolOpt false "Install Bambu Studio (optional; disabled by default in favor of OrcaSlicer).";
  };

  config = mkIf (cfg.enable && isGraphical) {
    home = {
      packages =
        optional cfg.orcaSlicer.enable orcaSlicerPackage
        ++ optional cfg.freecad.enable pkgs.freecad
        ++ optional cfg.preview.enable pkgs.f3d
        ++ optionals cfg.ftpTools.enable [
          pkgs.curl
          pkgs.lftp
        ]
        ++ optional cfg.mqttTools.enable pkgs.mosquitto
        ++ optional cfg.bambuStudio.enable bambuStudioPackage;

      # The plugin's "Install / Update Bamboo Network Library" action writes
      # libbambu_networking.so into <config>/OrcaSlicer/plugins/ and expects
      # its own orca_plugins/open_bambu_networking/ tree to be user-writable.
      # Copy writable files instead of symlinking the directory to the store.
      #
      # Also install the bundled open-source aarch64 libraries into plugins/:
      # OrcaSlicer's built-in network-plugin installer downloads the official
      # x86_64 Bambu library, which a native aarch64 OrcaSlicer cannot dlopen
      # (and FEX cannot help with a dlopen inside an aarch64 process). The
      # bundled files are persano/bamboo-network (fork of
      # ClusterM/open-bamboo-networking) built for linux_arm64.
      activation = mkIf cfg.bambooNetworkPlugin.enable {
        bambooNetworkPlugin = inputs.home-manager.lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          pluginDir="${config.xdg.configHome}/OrcaSlicer/orca_plugins/open_bambu_networking"
          pluginsDir="${config.xdg.configHome}/OrcaSlicer/plugins"
          run mkdir -p "$pluginDir" "$pluginsDir"
          if [ -d "$pluginDir" ]; then
            run chmod -R u+rwX "$pluginDir"
          fi
          run cp -r --no-preserve=mode,ownership ${bambooNetworkPlugin}/. "$pluginDir/"
          run chmod -R u+rwX "$pluginDir"

          srcDir="${bambooNetworkPlugin}/bin/${pluginBinDir}"
          run install -m 0644 "$srcDir/libbambu_networking.so" "$pluginsDir/libbambu_networking.so"
          run install -m 0644 "$srcDir/libbambu_networking.so" "$pluginsDir/libbambu_networking_02.08.04.so"
          for f in libbambu_networking_02.08.01.so libbambu_networking_02.09.01.so libbambu_networking_02.09.02.so libBambuSource.so liblive555.so; do
            if [ -f "$srcDir/$f" ]; then
              run install -m 0644 "$srcDir/$f" "$pluginsDir/$f"
            fi
          done
        '';
      };
    };
  };
}
