# Bitwarden-backed interactive secrets.
#
# Design goals:
#   * No plaintext secret files for interactive tooling, ever. Secrets live in
#     the vault and are handed to processes only for the lifetime of an
#     explicitly entered auth session (k8s-auth / rclone-auth via jit-auth).
#   * Long-running services keep using sops-nix (/run/secrets); this module
#     only covers the interactive surface.
#   * rbw + RBW_UNLOCK_TIMEOUT powers the one-shot helpers: unlock -> grab ->
#     auto-relock. jit-auth (bw CLI) powers the session shells.
#
# Session flow:
#   k8s-auth      # unlock once, config held in RAM by jit-auth-broker,
#                 # PATH wrapper for kubectl/virtctl, exit destroys everything
#   rclone-auth   # same for rclone via RCLONE_CONFIG
#   sops-auth     # same for sops: age key (secure note) -> SOPS_AGE_KEY_FILE
#   bao-auth      # same for openbao: token (secure note) -> BAO_TOKEN,
#                 # internal BAO_ADDR is static config, not a secret
#   bao-k8s-auth  # COMBO shell: openbao + k8s slots, ONE unlock, both
#                 # wrapper sets on PATH
#
# One-shot grabs (nothing persists):
#   eval "$(bw-grab password my-item -- MY_VAR)"
#   bw-run MY_VAR my-item -- some-command
#   rclone-load rclone-config listremotes
#
# SECURITY POSTURE: session scoping, not same-UID isolation. A malicious
# process already running as your user can ptrace//proc its way to anything
# this module holds. The point is: no credentials on disk, no globally
# exported credentials, no cross-session reuse. See ./README.md.
{
  options,
  config,
  lib,
  pkgs,
  inputs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.security.bitwarden;

  rbw = "${pkgs.rbw}/bin/rbw";

  unlockScript = pkgs.writeShellScriptBin "bw-unlock" ''
    exec ${rbw} unlock
  '';

  lockScript = pkgs.writeShellScriptBin "bw-lock" ''
    exec ${rbw} lock
  '';

  # bw-grab <FIELD> <ITEM> [-- VARNAME]
  #   prints the value, or an `export VARNAME=...` line for eval
  grabScript = pkgs.writeShellScriptBin "bw-grab" ''
    set -euo pipefail
    if [ "$#" -lt 2 ]; then
      echo 'usage: bw-grab <FIELD> <BW_ITEM> [-- VARNAME]' >&2
      exit 64
    fi
    field="$1"
    item="$2"
    shift 2
    if [ "''${1:-}" = "--" ]; then
      shift
      [ "$#" -eq 1 ] || { echo 'bw-grab: expected one variable name after --' >&2; exit 64; }
      value=$(${rbw} get --field "$field" "$item")
      printf 'export %s=%q\n' "$1" "$value"
    else
      ${rbw} get --field "$field" "$item"
    fi
  '';

  # bw-run <ENV_VAR_NAME> <BW_ITEM> -- <command> [args...]
  #   one-shot: secret exported into the child process only, then exec
  runScript = pkgs.writeShellScriptBin "bw-run" ''
    set -euo pipefail
    if [ "$#" -lt 4 ]; then
      echo 'usage: bw-run <ENV_VAR_NAME> <BW_ITEM> -- <command> [args...]' >&2
      exit 64
    fi
    varname="$1"
    item="$2"
    shift 2
    [ "''${1:-}" = "--" ] || { echo 'bw-run: expected -- between <BW_ITEM> and the command' >&2; exit 64; }
    shift
    value=$(${rbw} get "$item")
    export "''${varname}=''${value}"
    exec "$@"
  '';

  # rclone-load <BW_ITEM> [rclone args...]
  #   one-shot: whole rclone.conf from the vault, materialized to a 0600
  #   tmpfs file for exactly one command, then removed.
  rcloneLoad = pkgs.writeShellScriptBin "rclone-load" ''
    set -euo pipefail
    [ "$#" -ge 1 ] || { echo 'usage: rclone-load <BW_ITEM> [rclone args...]' >&2; exit 64; }
    item="$1"
    shift
    value=$(${rbw} get "$item")
    dir="''${XDG_RUNTIME_DIR:-/tmp}"
    conf=$(mktemp "$dir/rclone.conf.XXXXXX")
    trap 'rm -f "$conf"' EXIT INT TERM
    printf '%s\n' "$value" > "$conf"
    chmod 600 "$conf"
    ${pkgs.rclone}/bin/rclone --config "$conf" "$@"
  '';

  argocdLogin = pkgs.writeShellScriptBin "argocd-login" ''
    set -euo pipefail
    server="''${ARGOCD_SERVER:?set ARGOCD_SERVER, e.g. argocd.example.com}"
    item="''${ARGOCD_BW_ITEM:-${cfg.kubernetes.argoCd.item}}"
    password=$(${rbw} get --field "''${ARGOCD_BW_FIELD:-${cfg.kubernetes.argoCd.field}}" "$item")
    exec ${pkgs.argocd}/bin/argocd login "$server" --username "''${ARGOCD_USER:-admin}" --password "$password" "$@"
  '';

  helmRegistryLogin = pkgs.writeShellScriptBin "helm-registry-login" ''
    set -euo pipefail
    [ "$#" -ge 1 ] || { echo 'usage: helm-registry-login <REGISTRY> [BW_ITEM]' >&2; exit 64; }
    registry="$1"
    item="''${2:-${cfg.kubernetes.helmRegistry.item}}"
    password=$(${rbw} get --field "''${HELM_BW_FIELD:-${cfg.kubernetes.helmRegistry.field}}" "$item")
    printf '%s' "$password" | ${pkgs.kubernetes-helm}/bin/helm registry login --username "''${HELM_REGISTRY_USER:-${cfg.kubernetes.helmRegistry.username}}" --password-stdin "$registry"
  '';

  jitAuthPkg = inputs.jit-auth.packages.${pkgs.stdenv.hostPlatform.system}.default;

  # Muscle-memory shims for the old shell composer & ls command.
  authShim = pkgs.writeShellScriptBin "auth" ''
    exec ${jitAuthPkg}/bin/jit-auth run "$@"
  '';
  jitAuthLsShim = pkgs.writeShellScriptBin "jit-auth-ls" ''
    exec ${jitAuthPkg}/bin/jit-auth ls "$@"
  '';

  baoStaticEnv =
    optionalAttrs (cfg.bao.address != "") { BAO_ADDR = cfg.bao.address; }
    // optionalAttrs (cfg.bao.namespace != "") { BAO_NAMESPACE = cfg.bao.namespace; };
  k8sUsesBao = cfg.kubernetes.source == "openbao";
  rcloneUsesBao = cfg.rclone.source == "openbao";
  sopsUsesBao = cfg.sops.source == "openbao";
in
{
  options.${namespace}.security.bitwarden = with types; {
    enable = mkBoolOpt false "Whether or not to enable Bitwarden-backed interactive secrets (rbw one-shots + jit-auth session shells).";

    email = mkOpt types.str "kylepzak" "Bitwarden account email used for `rbw`.";
    serverUrl =
      mkOpt types.str "https://vault.bitwarden.com"
        "Bitwarden server URL (change for self-hosted vaultwarden).";
    unlockTimeout =
      mkOpt types.int 5
        "Seconds the vault stays unlocked after an rbw grab; 0 keeps it unlocked (discouraged).";
    noSync = mkOpt types.bool false "Skip vault sync before each rbw grab (faster, stale-tolerant).";
    nonInteractive =
      mkOpt types.bool false
        "Never prompt for the master password; fail instead (RBW_NONINTERACTIVE=1).";
    configFile =
      mkOpt (types.nullOr types.path) null
        "Custom rbw config file; when null a standard one is generated.";


    keyring = {
      enable =
        mkOpt types.bool false
          "Read Bitwarden email (line 1) and master password (line 2) from an external local keyring helper (e.g. fido2-keyring-get). Falls back to interactive bw prompts on any failure.";
      entry =
        mkOpt types.str "bitwarden/credentials"
          "Keyring entry name holding line 1 = Bitwarden email, line 2 = master password (value never stored in Nix/git).";
      getCommand =
        mkOpt types.str "fido2-keyring-get"
          "Executable invoked as `<getCommand> <entry>` to print credentials to stdout on one-shot login/unlock.";
    };
    rclone = {
      enable =
        mkOpt types.bool true
          "Enable rclone helpers (rclone-load one-shot + rclone-auth session shell).";
      source =
        mkOpt (types.enum [ "bitwarden" "openbao" ]) "bitwarden"
          "Upstream secret store for the rclone session slot.";
      configItem =
        mkOpt types.str "REPLACE-ME"
          "Bitwarden item (secure note) holding the raw rclone.conf.";
      baoPath =
        mkOpt types.str ""
          "OpenBao KV path when source = \"openbao\" (e.g. \"k8s/data/rclone/config\").";
      baoField =
        mkOpt types.str "config"
          "OpenBao KV field holding the raw rclone.conf.";
      writeback =
        mkOpt types.bool false
          "If true, persist modified non-empty rclone.conf back on session exit (OpenBao KV v2 uses CAS; Bitwarden edits item .notes).";
    };

    sops = {
      enable =
        mkOpt types.bool true
          "Enable the sops-auth session shell (raw age secret key from Bitwarden or OpenBao).";
      source =
        mkOpt (types.enum [ "bitwarden" "openbao" ]) "bitwarden"
          "Upstream secret store for the sops session slot.";
      keyItem =
        mkOpt types.str "REPLACE-ME"
          "Bitwarden item (secure note) holding ONLY the age secret key line (AGE-SECRET-KEY-...)";
      baoPath =
        mkOpt types.str ""
          "OpenBao KV path when source = \"openbao\" (e.g. \"k8s/data/sops/age\").";
      baoField =
        mkOpt types.str "key"
          "OpenBao KV field holding the raw age secret key.";
      writeback =
        mkOpt types.bool false
          "If true, persist modified non-empty age key back on session exit.";
    };

    bao = {
      enable =
        mkOpt types.bool true
          "Enable the bao-auth and bao-k8s-auth session shells.";
      source =
        mkOpt (types.enum [ "bitwarden" "openbao" "openbao-self" ]) "bitwarden"
          "Upstream source for the bao slot (\"openbao-self\" injects the ephemeral token minted from bao.keyring).";
      tokenItem =
        mkOpt types.str "REPLACE-ME"
          "Bitwarden item (secure note) holding ONLY the raw OpenBao token.";
      adminTokenItem =
        mkOpt types.str ""
          "Optional Bitwarden item holding a backup/admin OpenBao token. When set, exposes a separate bao-admin-auth shell alongside bao-auth.";
      baoPath =
        mkOpt types.str ""
          "OpenBao KV path when source = \"openbao\".";
      baoField =
        mkOpt types.str "token"
          "OpenBao KV field holding the raw OpenBao token.";
      address =
        mkOpt types.str ""
          "Internal OpenBao address (BAO_ADDR), e.g. https://bao.internal:8200. Not a secret — safe for the store.";
      namespace =
        mkOpt types.str ""
          "Optional OpenBao namespace (BAO_NAMESPACE). Exported into the session shell only when set.";
      keyring = {
        enable =
          mkOpt types.bool false
            "Read OpenBao auth credentials (approle / userpass / token) from the external local keyring helper.";
        entry =
          mkOpt types.str "openbao/credentials"
            "Keyring entry name holding OpenBao auth material (never stored in Nix/git).";
        authMount =
          mkOpt types.str ""
            "Optional default OpenBao auth mount override (e.g. \"approle\").";
      };
    };

    kubernetes = {
      enable = mkOpt types.bool true "Enable the k8s-auth session shell (raw kubeconfig from Bitwarden or OpenBao).";
      source =
        mkOpt (types.enum [ "bitwarden" "openbao" ]) "bitwarden"
          "Upstream secret store for the k8s session slot.";
      kubeconfigItem =
        mkOpt types.str "REPLACE-ME"
          "Bitwarden item (secure note) holding the raw kubeconfig.";
      baoPath =
        mkOpt types.str ""
          "OpenBao KV path when source = \"openbao\" (e.g. \"k8s/data/kubeconfig\").";
      baoField =
        mkOpt types.str "kubeconfig"
          "OpenBao KV field holding the raw kubeconfig.";
      writeback =
        mkOpt types.bool false
          "If true, persist modified non-empty kubeconfig back on session exit (usually leave false so kubectx/kubens switches stay session-local).";
      argoCd = {
        enable = mkOpt types.bool true "Install the argocd-login one-shot helper.";
        item = mkOpt types.str "argocd-password" "Bitwarden item holding the Argo CD password.";
        field = mkOpt types.str "password" "Bitwarden field of the Argo CD item.";
      };
      helmRegistry = {
        enable = mkOpt types.bool true "Install the helm-registry-login one-shot helper.";
        item = mkOpt types.str "helm-registry" "Bitwarden item holding the registry secret.";
        field = mkOpt types.str "password" "Bitwarden field of the registry item.";
        username =
          mkOpt types.str ""
            "Default registry username (HELM_REGISTRY_USER overrides at runtime).";
      };
    };
  };

  config = mkIf cfg.enable {
    programs.jit-auth = {
      enable = true;
      package = jitAuthPkg;

      backend.bitwarden = {
        server_url = cfg.serverUrl;
        bw_bin = "${pkgs.bitwarden-cli}/bin/bw";
        keyring_enable = cfg.keyring.enable;
        keyring_entry = cfg.keyring.entry;
        keyring_get_bin = cfg.keyring.getCommand;
      };

      backend.openbao = {
        addr = cfg.bao.address;
        namespace = cfg.bao.namespace;
        keyring_enable = cfg.bao.keyring.enable;
        keyring_entry = cfg.bao.keyring.entry;
        keyring_get_bin = cfg.keyring.getCommand;
        auth_mount = cfg.bao.keyring.authMount;
        revoke_on_exit = true;
      };

      slots =
        optionalAttrs cfg.kubernetes.enable {
          k8s = {
            source = cfg.kubernetes.source;
            item = cfg.kubernetes.kubeconfigItem;
            path = cfg.kubernetes.baoPath;
            field = cfg.kubernetes.baoField;
            writeback = cfg.kubernetes.writeback;
          };
        }
        // optionalAttrs cfg.rclone.enable {
          rclone = {
            source = cfg.rclone.source;
            item = cfg.rclone.configItem;
            path = cfg.rclone.baoPath;
            field = cfg.rclone.baoField;
            writeback = cfg.rclone.writeback;
          };
        }
        // optionalAttrs cfg.sops.enable {
          sops = {
            source = cfg.sops.source;
            item = cfg.sops.keyItem;
            path = cfg.sops.baoPath;
            field = cfg.sops.baoField;
            writeback = cfg.sops.writeback;
          };
        }
        // optionalAttrs cfg.bao.enable {
          bao = {
            source = if cfg.bao.source == "openbao-self" then "openbao_self" else cfg.bao.source;
            item = cfg.bao.tokenItem;
            path = cfg.bao.baoPath;
            field = cfg.bao.baoField;
            writeback = false;
          };
        }
        // optionalAttrs (cfg.bao.enable && cfg.bao.adminTokenItem != "") {
          bao-admin = {
            source = "bitwarden";
            item = cfg.bao.adminTokenItem;
            writeback = false;
          };
        };

      apps =
        optionalAttrs cfg.kubernetes.enable {
          k8s = {
            slots = [ "k8s" ];
            wrappers = {
              kubectl = "${pkgs.kubectl}/bin/kubectl";
              kubectx = "${pkgs.kubectx}/bin/kubectx";
              kubens = "${pkgs.kubectx}/bin/kubens";
              k9s = "${pkgs.k9s}/bin/k9s";
              virtctl = "${pkgs.kubevirt}/bin/virtctl";
            };
            required_env = optional k8sUsesBao "BAO_ADDR";
            static_env = optionalAttrs k8sUsesBao baoStaticEnv;
            bindings = map (cmd: {
              inherit cmd;
              var = "KUBECONFIG";
              slot = "k8s";
              mode = "fd";
            }) [ "kubectl" "kubectx" "kubens" "k9s" "virtctl" ];
          };
        }
        // optionalAttrs cfg.rclone.enable {
          rclone = {
            slots = [ "rclone" ];
            wrappers.rclone = "${pkgs.rclone}/bin/rclone";
            required_env = optional rcloneUsesBao "BAO_ADDR";
            static_env = optionalAttrs rcloneUsesBao baoStaticEnv;
            bindings = [
              {
                cmd = "rclone";
                var = "RCLONE_CONFIG";
                slot = "rclone";
                mode = if cfg.rclone.writeback then "tmpfile" else "fd";
              }
            ];
          };
        }
        // optionalAttrs cfg.sops.enable {
          sops = {
            slots = [ "sops" ];
            wrappers.sops = "${pkgs.sops}/bin/sops";
            required_env = optional sopsUsesBao "BAO_ADDR";
            static_env = optionalAttrs sopsUsesBao baoStaticEnv;
            bindings = [
              {
                cmd = "sops";
                var = "SOPS_AGE_KEY_FILE";
                slot = "sops";
                mode = "fd";
              }
            ];
          };
        }
        // optionalAttrs cfg.bao.enable {
          bao = {
            slots = [ "bao" ];
            wrappers.bao = "${pkgs.openbao}/bin/bao";
            required_env = [ "BAO_ADDR" ];
            static_env = baoStaticEnv;
            bindings = [
              {
                cmd = "bao";
                var = "BAO_TOKEN";
                slot = "bao";
                mode = "value";
              }
            ];
          };
        }
        // optionalAttrs (cfg.bao.enable && cfg.bao.adminTokenItem != "") {
          bao-admin = {
            slots = [ "bao-admin" ];
            wrappers.bao = "${pkgs.openbao}/bin/bao";
            required_env = [ "BAO_ADDR" ];
            static_env = baoStaticEnv;
            bindings = [
              {
                cmd = "bao";
                var = "BAO_TOKEN";
                slot = "bao-admin";
                mode = "value";
              }
            ];
          };
        };
    };

    home = {
      packages = [
        pkgs.rbw
        pkgs.pinentry-curses
        pkgs.bitwarden-cli
        authShim
        jitAuthLsShim
        unlockScript
        lockScript
        grabScript
        runScript
      ]
      ++ optionals cfg.rclone.enable [ rcloneLoad ]
      ++ optionals cfg.kubernetes.enable (
        optionals cfg.kubernetes.argoCd.enable [ argocdLogin ]
        ++ optionals cfg.kubernetes.helmRegistry.enable [ helmRegistryLogin ]
      );

      # rbw reads these in every session: the vault re-locks itself after each
      # grab, and sync/prompt behavior is centrally controlled.
      sessionVariables = {
        RBW_UNLOCK_TIMEOUT = toString cfg.unlockTimeout;
      }
      // optionalAttrs cfg.noSync { RBW_NO_SYNC = "1"; }
      // optionalAttrs cfg.nonInteractive { RBW_NONINTERACTIVE = "1"; };
    };

    xdg.configFile = {
      "rbw/config.json" = mkIf (cfg.configFile == null) {
        text = builtins.toJSON {
          email = cfg.email;
          baseserver = cfg.serverUrl;
          pinentry = "pinentry-curses";
          unlock_timeout = cfg.unlockTimeout;
        };
      };
    };
  };
}
