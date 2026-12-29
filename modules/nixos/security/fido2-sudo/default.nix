{
  config,
  lib,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.security.fido2Sudo;
  sudoAuthorizedKeysDir = "/etc/security/fido2-sudo-authorized-keys";

  # Only hardware-backed FIDO2 keys are allowed to satisfy sudo. A plain
  # ed25519/rsa key would sign without a touch and turn this into passwordless
  # sudo, which is explicitly not acceptable.
  isFido2SkKey =
    key:
    hasPrefix "sk-ssh-ed25519@openssh.com " key || hasPrefix "sk-ecdsa-sha2-nistp256@openssh.com " key;
in
{
  options.${namespace}.security.fido2Sudo = with types; {
    enable = mkBoolOpt false "Require a FIDO2 security-key touch for sudo via pam_rssh and a forwarded ssh-agent. No password fallback.";
    user = mkOpt str "kylepzak" "User allowed to authenticate sudo with a FIDO2 security key.";
    cue = mkBoolOpt false "Emit pam_rssh's PAM_TEXT_INFO touch cue (can trip non-TTY sudo calls).";
    authorizedKeys =
      mkOpt (listOf str) [ ]
        "OpenSSH FIDO2 sk-* public keys allowed for sudo. Must not contain no-touch-required.";
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.authorizedKeys != [ ];
        message = "${namespace}.security.fido2Sudo.authorizedKeys must list at least one FIDO2 sk-* public key.";
      }
      {
        assertion = all isFido2SkKey cfg.authorizedKeys;
        message = "${namespace}.security.fido2Sudo.authorizedKeys may only contain sk-ssh-ed25519@openssh.com or sk-ecdsa-sha2-nistp256@openssh.com keys.";
      }
      {
        assertion = all (key: !(hasInfix "no-touch-required" key)) cfg.authorizedKeys;
        message = "${namespace}.security.fido2Sudo.authorizedKeys must not set no-touch-required; sudo must require a physical touch.";
      }
      {
        assertion = !config.security.sudo.enable || config.security.sudo.wheelNeedsPassword;
        message = "FIDO2 sudo requires security.sudo.wheelNeedsPassword = true; NOPASSWD would bypass the FIDO2 challenge.";
      }
      {
        assertion = !config.security.sudo-rs.enable || config.security.sudo-rs.wheelNeedsPassword;
        message = "FIDO2 sudo requires security.sudo-rs.wheelNeedsPassword = true; NOPASSWD would bypass the FIDO2 challenge.";
      }
    ];

    # pam_rssh asks the client-side ssh-agent to sign with an authorized sk-*
    # key. The YubiKey requires a touch for the signature; the forwarded agent
    # is the transport, not a cache of a reusable password.
    security.pam.rssh.enable = true;
    security.pam.rssh.settings = {
      auth_key_file = "${sudoAuthorizedKeysDir}/$ruser";
      cue = cfg.cue;
    };

    # Authentication is FIDO2-only. unixAuth = false removes pam_unix from the
    # sudo auth stack, so even a password set later cannot satisfy sudo.
    security.pam.services.sudo = {
      rssh = true;
      unixAuth = false;
    };
    security.pam.services.sudo-i = {
      rssh = true;
      unixAuth = false;
    };

    environment.etc."security/fido2-sudo-authorized-keys/${cfg.user}" = {
      text = concatStringsSep "\n" cfg.authorizedKeys + "\n";
      mode = "0444";
    };
  };
}
