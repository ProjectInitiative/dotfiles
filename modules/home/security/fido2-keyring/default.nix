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
  pkg = pkgs.${namespace}.fido2-keyring.override {
    includeYubikeyPiv = cfg.fido2Plugin == "yubikey";
  };
in
{
  options.${namespace}.security.fido2-keyring = with types; {
    enable = mkBoolOpt false "Whether to install the multi-key FIDO2 + age local keyring (standard passage layout, PIN + touch only).";
    fido2Plugin =
      mkOpt (types.enum [ "fido2-hmac" "yubikey" ]) "fido2-hmac"
        "FIDO2 age plugin bundled alongside age/passage: 'fido2-hmac' (any FIDO2 key, PIN+touch) or 'yubikey' (PIV).";
  };

  config = mkIf cfg.enable {
    home.packages = [
      pkg
      pkgs.passage
      pkgs.age
      pkgs.age-plugin-fido2-hmac
      pkgs.libfido2
    ]
    ++ optional (cfg.fido2Plugin == "yubikey") pkgs.age-plugin-yubikey;
  };
}
