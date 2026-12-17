{ channels, inputs, ... }:
final: prev:
let
  unwrapped = channels.ai-tools.antigravity-cli;
  fhsInterp =
    if final.stdenv.hostPlatform.isAarch64 then
      "/lib/ld-linux-aarch64.so.1"
    else
      "/lib64/ld-linux-x86-64.so.2";
  agyUnwrappedFhs =
    final.runCommand "antigravity-cli-fhs-unwrapped"
      {
        nativeBuildInputs = [ final.patchelf ];
      }
      ''
        mkdir -p "$out/bin"
        cp "${unwrapped}/bin/agy" "$out/bin/agy"
        chmod +w "$out/bin/agy"
        patchelf --set-interpreter "${fhsInterp}" --remove-rpath "$out/bin/agy"
      '';
in
{
  antigravity-cli = final.buildFHSEnv {
    name = "agy";
    targetPkgs = pkgs: [
      pkgs.glibc
      pkgs.bubblewrap
      pkgs.bashInteractive
      pkgs.coreutils
      pkgs.git
      pkgs.ripgrep
      pkgs.python3
      pkgs.nix
      pkgs.nh
    ];
    runScript = "${agyUnwrappedFhs}/bin/agy";
    meta = unwrapped.meta or { };
  };
}
