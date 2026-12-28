{
  lib,
  stdenv,
  bash,
  bitwarden-cli,
  kubectl,
  kubectx,
  k9s,
  kubevirt,
  rclone,
  sops,
  openbao,
  jq,
  # Bitwarden item identifiers (UUID or name). Identifiers only — secret
  # contents never enter the store. Overridden from the module.
  k8sBitwardenItem ? "REPLACE-ME",
  rcloneBitwardenItem ? "REPLACE-ME",
  sopsBitwardenItem ? "REPLACE-ME",
  baoBitwardenItem ? "REPLACE-ME",
  # Optional per-slot upstream source ("bitwarden" default; "openbao" reads KV
  # via `bao read <path>` + jq; "openbao-self" reuses the minted BAO_TOKEN).
  k8sSource ? "bitwarden",
  k8sBaoPath ? "",
  k8sBaoField ? "kubeconfig",
  k8sWriteback ? false,
  rcloneSource ? "bitwarden",
  rcloneBaoPath ? "",
  rcloneBaoField ? "config",
  rcloneWriteback ? false,
  sopsSource ? "bitwarden",
  sopsBaoPath ? "",
  sopsBaoField ? "key",
  sopsWriteback ? false,
  baoSource ? "bitwarden",
  baoBaoPath ? "",
  baoBaoField ? "token",
  # Internal OpenBao address (BAO_ADDR). An identifier, not a secret — safe
  # for the store; the TOKEN is the secret and lives in Bitwarden / keyring.
  baoAddress ? "",
  # Optional OpenBao namespace (BAO_NAMESPACE). Exported only when set.
  baoNamespace ? "",
  # Optional external local keyring lookup (e.g. `fido2-keyring-get <entry>`).
  # Entry name only — credentials never enter the store.
  keyringEnable ? false,
  keyringEntry ? "bitwarden/credentials",
  keyringGetBin ? "fido2-keyring-get",
  baoKeyringEnable ? false,
  baoKeyringEntry ? "openbao/credentials",
  baoAuthMount ? "",
}:

# jit-auth — temporary authenticated development shells.
#
#   auth <app> [<app>...]  dynamic composer: combine ANY subset of apps into
#                          one session — single bw unlock, one fetch per
#                          item, all wrapper sets on PATH, exit destroys
#                          everything. Apps are registered by build-time
#                          fragment files (auth-fragments/<app>.sh).
#   <app>-auth             single-app shortcut (execs `auth <app>`).
#   jit-auth-run           core: unlock bw once, fetch EVERY item once,
#                          start one jit-auth-broker PER SECRET SLOT (each
#                          owns ONE session-lifetime mutable memfd), spawn
#                          $SHELL with session PATH wrappers, clean up.
#   jit-auth-broker        python helper: holds one secret in an anonymous
#                          RAM-only memfd; every wrapped invocation receives
#                          a fresh open-file description of that SAME memfd
#                          over SCM_RIGHTS (independent offsets, shared
#                          mutable content) — kubectx/kubens rewrites
#                          persist for the session without any named file.
#                          Bindings: --env VAR -> VAR=/proc/self/fd/N;
#                          --env-value VAR -> VAR=<literal content>.
#
# App registry (secrets slot, wrapped commands, bindings):
#   k8s     kubectl kubectx kubens k9s virtctl  (KUBECONFIG=/proc/self/fd/N)
#   rclone  rclone                      (RCLONE_CONFIG=/proc/self/fd/N)
#   sops    sops                        (SOPS_AGE_KEY_FILE=/proc/self/fd/N,
#                                        secure note = raw age secret key)
#   bao     bao                         (BAO_TOKEN=<literal>, BAO_ADDR +
#                                        optional BAO_NAMESPACE static)
# e.g. `auth bao k8s` = openbao + k8s in one shell with ONE unlock.
let
  k8sWrappers = "kubectl:${kubectl}/bin/kubectl kubectx:${kubectx}/bin/kubectx kubens:${kubectx}/bin/kubens k9s:${k9s}/bin/k9s virtctl:${kubevirt}/bin/virtctl";
  k8sBindings = "kubectl:KUBECONFIG=k8s kubectx:KUBECONFIG=k8s kubens:KUBECONFIG=k8s k9s:KUBECONFIG=k8s virtctl:KUBECONFIG=k8s";
  baoStaticEnv = lib.concatStringsSep "\n" (
    lib.filter (l: l != "") [
      (lib.optionalString (baoAddress != "") ''export BAO_ADDR="${baoAddress}"'')
      (lib.optionalString (baoNamespace != "") ''export BAO_NAMESPACE="${baoNamespace}"'')
    ]
  );
  mkSlot =
    slot: source: bwItem: baoPath: baoField:
    if source == "openbao-self" then
      "${slot}:bao-self"
    else if source == "openbao" then
      "${slot}:bao:${baoPath}#${baoField}"
    else
      "${slot}:${bwItem}";
  usesBao = source: source == "openbao" || source == "openbao-self";
  # App registry: slot:<spec> secrets, cmd:/abs/path wrappers,
  # cmd:VAR[=+]<slot> bindings, required static env names, static exports.
  # One fragment + one <app>-auth shortcut generated per app.
  apps = {
    k8s = {
      secrets = mkSlot "k8s" k8sSource k8sBitwardenItem k8sBaoPath k8sBaoField;
      wrappers = k8sWrappers;
      bindings = k8sBindings;
      requiredEnv = lib.optionalString (usesBao k8sSource) "BAO_ADDR";
      staticEnv = lib.optionalString (usesBao k8sSource) baoStaticEnv;
      writebackSlots = lib.optionalString k8sWriteback "k8s";
    };
    rclone = {
      secrets = mkSlot "rclone" rcloneSource rcloneBitwardenItem rcloneBaoPath rcloneBaoField;
      wrappers = "rclone:${rclone}/bin/rclone";
      bindings = "rclone:RCLONE_CONFIG=rclone";
      requiredEnv = lib.optionalString (usesBao rcloneSource) "BAO_ADDR";
      staticEnv = lib.optionalString (usesBao rcloneSource) baoStaticEnv;
      writebackSlots = lib.optionalString rcloneWriteback "rclone";
    };
    sops = {
      secrets = mkSlot "sops" sopsSource sopsBitwardenItem sopsBaoPath sopsBaoField;
      wrappers = "sops:${sops}/bin/sops";
      bindings = "sops:SOPS_AGE_KEY_FILE=sops";
      requiredEnv = lib.optionalString (usesBao sopsSource) "BAO_ADDR";
      staticEnv = lib.optionalString (usesBao sopsSource) baoStaticEnv;
      writebackSlots = lib.optionalString sopsWriteback "sops";
    };
    bao = {
      secrets = mkSlot "bao" baoSource baoBitwardenItem baoBaoPath baoBaoField;
      wrappers = "bao:${openbao}/bin/bao";
      bindings = "bao:BAO_TOKEN=+bao";
      requiredEnv = "BAO_ADDR";
      staticEnv = baoStaticEnv;
      writebackSlots = "";
    };
  };
in
stdenv.mkDerivation {
  pname = "jit-auth";
  version = "0.5.0";

  src = ./.;

  nativeBuildInputs = [ ];
  dontUnpack = true;
  dontBuild = true;

  installPhase =
    let
      fragmentCalls = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          name: a:
          ''make_fragment ${name} "${a.secrets}" "${a.wrappers}" "${a.bindings}" "${a.requiredEnv}" ${lib.escapeShellArg a.staticEnv} "${a.writebackSlots}"''
        ) apps
      );
    in
    ''
      runHook preInstall
      mkdir -p $out/bin/auth-fragments

      install -Dm755 ${./jit-auth-broker} $out/bin/jit-auth-broker
      substitute ${./jit-auth-run} $out/bin/jit-auth-run \
        --subst-var-by keyringEnable ${if keyringEnable then "1" else "0"} \
        --subst-var-by keyringEntry "${keyringEntry}" \
        --subst-var-by keyringGetBin "${keyringGetBin}" \
        --subst-var-by baoKeyringEnable ${if baoKeyringEnable then "1" else "0"} \
        --subst-var-by baoKeyringEntry "${baoKeyringEntry}" \
        --subst-var-by baoAuthMount "${baoAuthMount}"
      chmod +x $out/bin/jit-auth-run
      patchShebangs $out/bin

      # make_fragment <app> <secrets> <wrappers> <bindings> <required_env> <static_env> <writeback_slots>
      # Writes the registry fragment and the single-app <app>-auth shortcut.
      make_fragment() {
        local app="$1" secrets="$2" wrappers="$3" bindings="$4" required_env="$5" static_env="$6" writeback_slots="$7"
        # static_env is embedded inside a double-quoted fragment argument and
        # later eval'd by the composer; escape embedded double quotes.
        static_env="''${static_env//\"/\\\"}"
        cat > $out/bin/auth-fragments/$app.sh <<FRAG_EOF
      # jit-auth app registry fragment (generated; identifiers/store paths only)
      jit_auth_register "$app" "$secrets" "$wrappers" "$bindings" "$required_env" "$static_env" "$writeback_slots"
      FRAG_EOF
        cat > $out/bin/$app-auth <<ALIAS_EOF
      #!/usr/bin/env bash
      exec "$out/bin/auth" "$app" "\$@"
      ALIAS_EOF
        chmod +x $out/bin/$app-auth
      }

      ${fragmentCalls}

      # auth — the dynamic composer (source of the usage list comes from the
      # fragments themselves, so new apps appear automatically).
      substitute ${./auth.sh.in} $out/bin/auth \
        --subst-var out \
        --subst-var-by bitwardenCli ${bitwarden-cli} \
        --subst-var-by openbao ${openbao} \
        --subst-var-by jq ${jq}
      chmod +x $out/bin/auth

      # jit-auth-ls — introspection helper: lists registered apps and one-shot
      # helpers. Self-locating (no substitution); prints identifiers only,
      # never secret contents.
      install -Dm755 ${./jit-auth-ls} $out/bin/jit-auth-ls

      runHook postInstall
    '';

  passthru = {
    apps = lib.attrNames apps;
  };

  meta = with lib; {
    description = "Bitwarden-backed temporary authenticated shells: dynamic `auth <app>...` composer (k8s, rclone, sops, bao)";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "auth";
  };
}
