{
  options,
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  ...
}:
with lib;
with lib.${namespace};
let
  user = config.${namespace}.user;

  nix-public-signing-key = "tugboat:r+QK20NgKO/RisjxQ8rtxctsc5kQfY5DFCgGqvbmNYc=";

  sops = config.sops;
  isLinux = pkgs.stdenv.isLinux;
  isDarwin = pkgs.stdenv.isDarwin;
  isNixOS = options ? environment; # NixOS always has environment option
  isHomeManager = options ? home; # Home Manager always has home option

  home-directory =
    if user.name == null then
      null
    else if isDarwin then
      "/Users/${user.name}"
    else
      "/home/${user.name}";

  # Helper function to decrypt sops files before evaluation
  parseYAMLOrJSONRaw = lib.${namespace}.mkParseYAMLOrJSON pkgs;
  decryptSopsFile =
    file:
    let
      # System builds should be idempotent. If this script fails, sensitiveNotSecret defaults to {}. Down stream consumers should be aware of this and add a check for that the property they are consuming exists, otherwise provide a default.
      # RIKS:
      # Depending on what data is included in this attr, a system could become unreachable if for example it has never been setup with sops before, and initially the key doesn't exist.
      # Mitigation: most systems are built from a baseline with nixos-anywhere or an ISO that already defines this secret, so the chances of the secret not being there are low. If not, simply re-run again after initial system switch (may need --offline mode if the IPs get cancelled.)

      decryptedFile =
        pkgs.runCommand "decrypt-sops"
          {
            # buildPackages: this derivation EXECUTES on the deploy machine
            # (e.g. the aarch64 slu-wsl guest building x86_64 hosts), so the
            # sops binary must match the BUILD platform. Using target pkgs.sops
            # here would require emulating an x86_64 sops at build time
            # (FEX cannot run Go 1.24+ binaries - see keel events 2026-12-07).
            nativeBuildInputs = [ pkgs.buildPackages.sops ];

            SOPS_AGE_KEY_FILE = sops.secrets.sensitive_not_secret_age_key.path;
            # not added to nix store because of /run
            # __nochroot = true;
            # sandbox-paths = [ sops.secrets.sensitive_not_secret_age_key.path ];
          }
          ''
            whoami
            sops -d ${file} > $out
          '';
    in
    parseYAMLOrJSONRaw (builtins.readFile decryptedFile);

  # Decrypt the sensitive SOPS file
  sensitiveNotSecret = decryptSopsFile ./sensitive/sensitive.enc.yaml;
in
{
  # Define options for sensitiveNotSecret
  options = {
    enableCommonEncryption = mkBoolOpt true "Whether or not to enable encryption handling";
    sensitiveNotSecret = mkOption {
      type = types.attrs;
      description = "Decrypted sensitive but not secret configuration";
      default = warnIfEmpty "sensitiveNotSecret" { };
    };
  };

  config = mkIf config.enableCommonEncryption (
    # common config
    {

      inherit sensitiveNotSecret;
      # this gets overriden when using // operator
      # sops = {
      #   # age.keyFile = mkIf isHomeManager "${home-directory}/.config/sops/age/key.txt";
      #   age.sshKeyPaths = [
      #     # (mkIf isHomeManager "${home-directory}/.ssh/id_ed25519")
      #     (mkIf isNixOS "/etc/ssh/ssh_host_ed25519_key")
      #   ];
      #   defaultSopsFile = ./secrets/secrets.enc.yaml;
      # };

      # nix.settings = {
      # THIS IS BREAKING BECAUSE IT IS OVERRIDING NIXOS CACHE FOR HOME_MANAGER
      #   trusted-public-keys = [ nix-public-signing-key ];
      #   # allow reading from /run/secrets/sensitive_not_secret_age_key
      #   allow-symlinked-store = true;
      #   # allow reading from /run/secrets/sensitive_not_secret_age_key and not putting in nix-store
      #   allowed-impure-host-deps = ["/run/secrets/sensitive_not_secret_age_key"];
      #   # allow-unsafe-native-code-during-evaluation = true;
      #   sandbox-paths = ["/run/secrets/sensitive_not_secret_age_key"];
      # };
    }

    # NixOS-specific configurations
    // optionalAttrs isNixOS (mkMerge [

      {
        sops = {
          defaultSopsFile = ./secrets/secrets.enc.yaml;
          age.sshKeyPaths = [
            "/etc/ssh/ssh_host_ed25519_key"
          ];
          secrets = {
            tailscale_ephemeral_auth_key = { };
            tailscale_auth_key = { };
            root_password.neededForUsers = true;
            user_password.neededForUsers = true;
            sensitive_not_secret_age_key = {
              # path = "/tmp/sensitive/age.key";
              group = "nixbld";
              mode = "640";
              # TESTING PURPOSES ONLY - so nix repl can read
              # mode = "444";
            };
            # Grafana service-account token for mcp-grafana (agent log access).
            # Value lives in secrets.enc.yaml; file content must be a systemd
            # EnvironmentFile line: GRAFANA_SERVICE_ACCOUNT_TOKEN=<token>
            mcp_grafana_sa_token = {
              mode = "0400";
            };
            # LiteLLM virtual key for agents hitting the authenticated gateway
            # (https://ai.taildeab2.ts.net). File content is just the sk-... key — pi's
            # providers.ai.apiKey reads it via "!cat /run/secrets/...".
            litellm_virtual_key = {
              owner = "kylepzak";
              mode = "0400";
            };
            # TODO: move this to user key
            kylepzak_atuin_key = {
              owner = "kylepzak";
            };
            kylepzak_atuin_password = {
              owner = "kylepzak";
            };
            kylepzak_ssh_key = {
              owner = "kylepzak";
            };
            # github_pat = {
            #   owner = "kylepzak";
            # };
            health_reporter_bot_api_token = { };
            telegram_chat_id = { };
            grafana_telegram_env = { };
            grafana_secret_key = { };
            attic_client_api_file = { };
          };
        };
      }
      # Use mkMerge to create the above config, sops paths, before creating nix.settings
      # which uses sops secrets paths
      {

        nix.settings = {
          trusted-users = [
            "@wheel"
            user.name
          ];
          trusted-public-keys = mkMerge [ [ nix-public-signing-key ] ];
          # sandbox = false;
          extra-sandbox-paths = [ sops.secrets.sensitive_not_secret_age_key.path ];
          # allow-symlinked-store = true;
        };
        inherit sensitiveNotSecret;

      }
    ])

    # Darwin-specific configurations
    // optionalAttrs (isDarwin && !isHomeManager) {
      # Other Darwin-specific configurations
      sops = {
        defaultSopsFile = ./secrets/secrets.enc.yaml;
        secrets = {
          sensitive_not_secret_age_key = { };
        };
      };
    }

    # Home Manager-specific configurations (both Darwin and Linux)
    # TODO this use case doesn't quite work yet. Specifically because home-manager's "lib" is not being passed (or accessible?) in this module.

    # // optionalAttrs isHomeManager {
    #   # For Home Manager, use home.activation to run the script
    #   home.activation.copySensitiveKey = lib.hm.dag.entryAfter ["writeBoundary"] ''
    #     $DRY_RUN_CMD ${copyKeyScript}
    #   '';

    #   # Other Home Manager-specific configurations
    #   sops = {
    #     defaultSopsFile = ./secrets/secrets.enc.yaml;
    #     age.sshKeyPaths = [
    #       # TODO: enable this once I get all user keys stored in repo
    #       # "${home-directory}/.ssh/id_ed25519"
    #       "/etc/ssh/ssh_host_ed25519_key"
    #       (mkIf isLinux "/etc/ssh/ssh_host_ed25519_key")
    #       (mkIf isDarwin "<Darwin-key-path>")
    #     ];
    #     secrets = {
    #       user_password = { };
    #       sensitive_not_secret_age_key = { };
    #     };
    #   };
    # }

  );
}
