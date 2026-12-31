# Reproducible OCI container image for NVIDIA Hyperflare (Flare), built by Nix.
# Usage:
#   nix build .#hyperflare-image && docker load < result
{
  callPackage,
  dockerTools,
  buildEnv,
  cacert,
  coreutils,
}:
let
  hyperflare = callPackage ../hyperflare { };
in
dockerTools.buildLayeredImage {
  name = "local/hyperflare";
  tag = "v${hyperflare.version}";

  contents = buildEnv {
    name = "hyperflare-image-root";
    paths = [
      hyperflare
      cacert
      coreutils
    ];
    pathsToLink = [
      "/bin"
      "/etc"
    ];
  };

  config = {
    Entrypoint = [ "/bin/flare" ];
    Env = [
      "SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt"
    ];
  };
}
