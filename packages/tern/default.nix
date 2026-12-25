# tern — "a neoterminal for the Electron-weary" (Stencil Labs)
# (https://github.com/stencil-hq/tern). Not in nixpkgs; upstream ships
# prebuilt release tarballs per platform (linux x86_64/aarch64, musl variants,
# macOS, Windows, Android). We package the glibc linux tarballs — the only
# thing in them is tern/tern plus the licence files.
#
# The binary targets generic glibc (interpreter /lib/ld-linux-aarch64.so.1,
# needs libstdc++.so.6 + libgcc_s.so.1) and dlopens its platform libraries at
# runtime (libwayland-client, libxcb, libxkbcommon(-x11), libEGL/GLESv2/GL,
# libvulkan), so: set-interpreter + RPATH over all of them.
{
  lib,
  stdenv,
  fetchurl,
  patchelf,
  gcc-unwrapped,
  wayland,
  libxcb,
  libxkbcommon,
  libglvnd,
  vulkan-loader,
}:
let
  version = "1.0.2";

  sources = {
    aarch64-linux = {
      url = "https://github.com/stencil-hq/tern/releases/download/v${version}/Tern-${version}-linux-arm64.tar.gz";
      hash = "sha256-qnbA/ObjytFz0FQuUfeCGu/n6HYwK3urbqRpswJYqJ4=";
    };
    x86_64-linux = {
      url = "https://github.com/stencil-hq/tern/releases/download/v${version}/Tern-${version}-linux-x86_64.tar.gz";
      hash = "sha256-NGXfcuDQF6ykElnilY/edklBXGs4fJDXm1Hfv5K0Bbo=";
    };
  };
in
stdenv.mkDerivation {
  pname = "tern";
  inherit version;

  src = fetchurl sources.${stdenv.hostPlatform.system};

  # tarball unpacks with a tern/ root
  sourceRoot = "tern";

  nativeBuildInputs = [ patchelf ];
  buildInputs = [
    wayland
    libxcb
    libxkbcommon
    libglvnd
    vulkan-loader
  ];
  dontBuild = true;
  dontStrip = true;
  # fixupPhase's patchELF runs `patchelf --shrink-rpath`, which drops every
  # entry that is not DT_NEEDED — exactly the dlopen'd platform libraries we
  # just put on the RPATH. We patch the interpreter/RPATH ourselves below.
  dontPatchELF = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/lib/tern $out/bin
    cp -r ./* $out/lib/tern/

    interpreter="$(cat $NIX_CC/nix-support/dynamic-linker)"
    libs="${lib.makeLibraryPath [
      gcc-unwrapped.lib
      wayland
      libxcb
      libxkbcommon
      libglvnd
      vulkan-loader
    ]}"
    patchelf --set-interpreter "$interpreter" $out/lib/tern/tern
    patchelf --set-rpath "$out/lib/tern:$libs" $out/lib/tern/tern

    ln -s $out/lib/tern/tern $out/bin/tern

    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/tern --version >/dev/null
    runHook postInstallCheck
  '';

  meta = {
    description = "Terminal with the workspace wired in (neoterminal)";
    homepage = "https://github.com/stencil-hq/tern";
    changelog = "https://github.com/stencil-hq/tern/blob/v${version}/app/tern/CHANGELOG.md";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "tern";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
