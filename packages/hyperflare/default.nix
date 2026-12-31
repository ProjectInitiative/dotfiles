# NVIDIA Hyperflare (Flare) — local inference runtime (Rust "Helios" core)
# (https://github.com/NVIDIA/hyperflare-inference). Upstream ships no official
# container images, only prebuilt release tarballs (linux x86_64/arm64).
#
# DT_NEEDED is just glibc + libgcc_s; libcuda.so.1 (via /run/opengl-driver/lib
# or CDI) and libibverbs.so.1 (optional RoCE) are dlopen'd at runtime, so we
# set RPATH directly instead of autoPatchelfHook's --shrink-rpath.
{
  lib,
  stdenv,
  fetchurl,
  patchelf,
  gcc-unwrapped,
  rdma-core,
  addDriverRunpath,
}:
let
  version = "0.8.0";

  sources = {
    aarch64-linux = {
      url = "https://github.com/NVIDIA/hyperflare-inference/releases/download/v${version}/flare-linux-arm64.tgz";
      hash = "sha256-nYYmiQCefm5glC9zTqTz1BI8re7cXTPCeVd3o8YX1Q4=";
    };
    x86_64-linux = {
      url = "https://github.com/NVIDIA/hyperflare-inference/releases/download/v${version}/flare-linux-x86_64.tgz";
      hash = "sha256-WPrrDenKeXQvW0vdqj2+edCCOEbBm+v5vaneCAqMVz8=";
    };
  };
in
stdenv.mkDerivation {
  pname = "hyperflare";
  inherit version;

  src = fetchurl sources.${stdenv.hostPlatform.system};
  sourceRoot = "flare";

  nativeBuildInputs = [
    patchelf
    addDriverRunpath
  ];
  buildInputs = [
    rdma-core
  ];

  dontBuild = true;
  dontStrip = true;
  dontPatchELF = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin $out/share/licenses/hyperflare
    install -m 0755 flare $out/bin/flare
    cp -r LICENSE NOTICE THIRD_PARTY_NOTICES.md licenses $out/share/licenses/hyperflare/

    interpreter="$(cat $NIX_CC/nix-support/dynamic-linker)"
    libs="${lib.makeLibraryPath [
      gcc-unwrapped.lib
      rdma-core
    ]}"
    patchelf --set-interpreter "$interpreter" $out/bin/flare
    patchelf --set-rpath "$libs" $out/bin/flare
    addDriverRunpath $out/bin/flare

    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/flare --version
    runHook postInstallCheck
  '';

  meta = {
    description = "NVIDIA Hyperflare (Flare) local LLM inference runtime";
    homepage = "https://github.com/NVIDIA/hyperflare-inference";
    license = lib.licenses.asl20;
    platforms = [
      "aarch64-linux"
      "x86_64-linux"
    ];
    mainProgram = "flare";
  };
}
