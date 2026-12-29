{
  options,
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.security.fido2-keyring;
in
{
  options.${namespace}.security.fido2-keyring = with types; {
    enable = mkBoolOpt false "Whether to install the multi-key FIDO2 + age local keyring (standard passage layout, PIN + touch only).";
    fido2Plugin =
      mkOpt (types.enum [ "fido2-hmac" "yubikey" ]) "fido2-hmac"
        "FIDO2 age plugin bundled alongside age/passage: 'fido2-hmac' (any FIDO2 key, PIN+touch) or 'yubikey' (PIV).";
  };

  config = mkIf cfg.enable {
    # The Rust `fido2-keyring` companion binary (and `fido2-keyring-*` symlinks)
    # are installed by `inputs.jit-auth`; keep its runtime tools here.
    home.packages = [
      pkgs.passage
      pkgs.age
      pkgs.age-plugin-fido2-hmac
      pkgs.libfido2
    ]
    ++ optional (cfg.fido2Plugin == "yubikey") pkgs.age-plugin-yubikey;
  };
}
