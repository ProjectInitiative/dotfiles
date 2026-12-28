# security.bitwarden — Bitwarden-backed interactive secrets

Long-running services keep using **sops-nix** (`/run/secrets`). This module
covers the **interactive** surface only. Nothing here ever writes a credential
to a named file on disk, git, or the Nix store.

## Commands

### Auth session shells (bw CLI + jit-auth broker) — dynamic composer

```text
auth <app> [<app>...]   ONE bw unlock, one fetch per item, ALL wrapper
                        sets on PATH — any subset, composed at runtime:

  auth k8s              kubectl/kubectx/kubens/k9s/virtctl, KUBECONFIG from vault
  auth bao              bao: BAO_TOKEN injected literally into the wrapped
                        process; BAO_ADDR (+optional BAO_NAMESPACE) are
                        static config (module options), not secrets
  auth bao k8s          openbao + kubernetes in ONE shell, ONE unlock
  auth bao k8s rclone sops   any combination — add more apps freely

<app>-auth              single-app shortcut (k8s-auth == auth k8s, etc.)

exit (or Ctrl-D) kills every broker; all secrets are gone.
```

Apps are registered by build-time fragments (`auth-fragments/<app>.sh`,
generated from the package's registry + module item options). Adding a new
app = one registry entry in `packages/jit-auth/default.nix` (secrets slot,
wrapped commands, bindings) — it then appears in `auth`, `<app>-auth`, and
`jit-auth-ls` automatically. The composer rejects unknown apps, duplicate
secret slots, and duplicate wrapped command names.

`jit-auth-ls` lists the installed session frontends (what each wraps,
which env var carries the credential, whether its Bitwarden item is
configured) plus the one-shot helpers found on PATH.

Inside the session:

- The vault cache (`data.json`) lives in RAM: `BITWARDENCLI_APPDATA_DIR`
  points at a fixed tmpfs dir (`/run/user/<uid>/bitwarden`) shared by all
  jit-auth sessions and in-session `bw` calls. The vault is downloaded once
  per boot — the first session after a reboot does a full `bw login` (2FA
  as configured), later sessions only `bw unlock` (master password) against
  the warm cache, and no `bw sync` runs unless `JIT_AUTH_SYNC=1` (freshness
  is per-boot by design). On reboot the tmpfs empties; nothing lands on
  persistent storage. (macOS hosts would need a `hdiutil ram://` disk
  instead — this module is Linux-only.) Session SECRETS remain per-session
  (broker memfd).

- `$PATH` gains a session-local wrapper dir, so plain `kubectl`, `kx`, `kn`,
  `k9s`, `rclone`, `bao` work in scripts, `make`, `python subprocess`,
  `sh -c`, ... — transparently.
- The broker holds each secret as **one anonymous, RAM-only memfd for the
  whole session** (one broker per secret slot; combo shells run several).
  Every invocation receives a fresh open-file description of that SAME
  memfd over `SCM_RIGHTS`: independent per-client offsets
  (concurrency-safe) but shared mutable content — so `kx`/`kn` rewrites
  persist across commands and `k9s` sees them. No named file anywhere ever
  contains a secret; nothing is discoverable by crawling
  `$XDG_RUNTIME_DIR`.
- Secrets the tool's CLI contract demands as a VALUE (e.g. `BAO_TOKEN`)
  are injected literally into the wrapped process env only
  (`--env-value` binding mode) — never exported into the session shell,
  never on disk. Everything else (kubeconfig, rclone.conf, age key)
  travels as an fd path (`/proc/self/fd/N`) and is never in any env.
- `BW_SESSION`, `KUBECONFIG_RAW`, `RCLONE_CONFIG_RAW`, `BAO_TOKEN` and
  global `KUBECONFIG` are never exported into the shell. Only the wrapped
  tool process itself receives its credential (fd path or literal value).
  Bitwarden is queried **once per session entry per item**, not per command.
- `exit` kills the broker (its memfd — the only copy — closes with it),
  removes the session dir (socket + wrappers), and the credential is gone.
  Traps cover INT/TERM. A new `k8s-auth` starts fresh from the vault.

### One-shot helpers (rbw, unlock -> grab -> auto-relock)

```text
bw-grab <FIELD> <ITEM> [-- VARNAME]   print value, or emit export line
bw-run <VAR> <ITEM> -- cmd...         secret exists in the child only
rclone-load <BW_ITEM> args...         whole rclone.conf, one command lifetime
argocd-login                          password from the vault
helm-registry-login <REGISTRY>        registry secret from the vault
bw-unlock / bw-lock                   manual vault control
jit-auth-ls                           list registered apps + one-shots
```

## Configuration

```nix
projectinitiative.security.bitwarden = {
  enable = true;
  kubernetes.kubeconfigItem = "<BW item UUID or name>";  # REPLACE-ME
  rclone.configItem = "<BW item UUID or name>";          # REPLACE-ME
  bao.tokenItem = "<BW item UUID or name>";              # REPLACE-ME: secure note = raw OpenBao token
  bao.address = "https://bao.internal:8200";             # static, not a secret
  bao.namespace = "";                                    # optional: BAO_NAMESPACE, unset = not exported
};
```

### Optional: External FIDO2 keyring (`fido2-keyring` / `passage`)

`jit-auth` stays decoupled from the keyring itself — it simply invokes
`fido2-keyring-get <entry>` once per `bw login` / `bw unlock` and passes
credentials only to the single `bw` child process (never exported, never on
disk, never logged). 3-tier login fallback from **one** PIN + touch:

1. **API key mode** (line 1 starts with `user.`): `client_id` / `client_secret`
   / `master_password` / optional `email` → `bw login --apikey` + `bw unlock`
   (no email, no 2FA prompt).
2. **Email/password fallback** (2-line format, or line 4 when API key fails):
   `bw login <email> --passwordenv BW_PASSWORD` (interactive 2FA).
3. **Manual interactive fallback** (no keyring entry or decrypt failure):
   normal `bw login --raw` / `bw unlock --raw`.

See `projectinitiative.security.fido2-keyring` (`packages/fido2-keyring`) for
multi-key enrollment (`primary`, `backup`, `nano`) using standard `passage`
layout (`~/.passage/identities` + `~/.passage/store/.age-recipients`):

```sh
fido2-keyring-add primary                     # enroll primary YubiKey
fido2-keyring-set bitwarden/credentials --bw-apikey  # or --lines for email+pw only
fido2-keyring-set openbao/credentials --bao-approle  # optional OpenBao AppRole auth
fido2-keyring-add backup --no-reencrypt       # swap back to primary, then fido2-keyring-reencrypt
fido2-keyring-ls
```

Enable in Nix (entry name only — no email or password in git):

```nix
projectinitiative.security.fido2-keyring.enable = true;
projectinitiative.security.bitwarden.keyring = {
  enable = true;
  entry = "bitwarden/credentials";
};
```

The raw kubeconfig / rclone.conf live in Bitwarden as **secure notes** by
default. To change Bitwarden extraction, edit `bw_fetch_config()` in
`packages/jit-auth/jit-auth-run`.

### Optional: OpenBao upstream (per-slot cutover)

Any slot (`kubernetes`, `rclone`, `sops`, `bao`) can be switched independently
from Bitwarden to OpenBao without changing how the broker, memfds, or wrappers
work:

- `source = "openbao"` with `baoPath = "<mount>/data/<path>"` and `baoField = "<key>"`
  fetches via `bao read -format=json` + `jq` (skips `bao kv get`'s
  `sys/internal/ui/mounts` preflight so restricted tokens work).
- `source = "openbao-self"` (on `bao` only) injects the freshly minted
  ephemeral token directly into `BAO_TOKEN` and revokes it on exit.
- `bao.keyring` reads `openbao/credentials` from `fido2-keyring-get` (auto-detects
  `approle`, `userpass`, `token`, or raw single-line token). AppRole/userpass
  tokens are minted per session via stdin JSON and revoked on shell exit.
- Pure OpenBao sessions never invoke `bw`; mixed combo sessions (`auth bao k8s`
  with one slot on each backend) unlock both once.

```nix
projectinitiative.security.bitwarden = {
  bao.keyring.enable = true;
  bao.source = "openbao-self";
  kubernetes = {
    source = "openbao";
    baoPath = "k8s/data/kubeconfig";
    baoField = "kubeconfig";
  };
  rclone = {
    source = "openbao";
    baoPath = "k8s/data/rclone/config";
    baoField = "config";
    writeback = true; # optional: persist refreshed tokens on exit (KV v2 CAS)
  };
};
```

**Opt-in writeback (`writeback = true`, default `false`):** if a slot's memfd
changed during the session and is non-empty on exit, `jit-auth-run` reads it
back via `jit-auth-broker dump` before stopping the broker or revoking any
ephemeral OpenBao token:

- **OpenBao KV v2:** writes `{options:{cas:<version>}, data:<merged>}`
  (preserves sibling keys, rejects concurrent overwrites). Requires `update`
  capability on that secret path.
- **Bitwarden:** updates item `.notes` via `bw encode | bw edit item` (no CAS;
  last writer wins).
- Leave `writeback = false` for `kubernetes` so `kubectx`/`kubens` context
  switches remain session-local and don't create noisy versions.

## Trust model / security limitations (read this)

This is **session scoping**, not same-UID isolation:

- Anything you deliberately launch **inside** `k8s-auth` may use the session's
  Kubernetes identity. That is the intended feature, not a leak.
- Anything launched **outside** (other terminal, LLM agent, cron) gets
  nothing: no env vars, no PATH wrapper, no reachable socket that survives
  ancestry checks — and crucially, **no named file to find**: the config is
  an anonymous memfd reachable only through the broker socket.
- A malicious process already running as the same Unix UID can defeat all of
  this via ptrace / `/proc` / injection (it could even talk to the broker if
  it spoofs ancestry — this is a capability boundary, not a wall). The
  system defends against: persistent credentials on disk, globally exported
  credentials, accidental discovery via directory crawling, and accidental
  cross-session reuse.

## Testing (fake credentials only)

`packages/jit-auth/test.sh` exercises the broker lifecycle with a fake
kubeconfig: once-per-session retrieval, PATH-wrapper invocation from
bash/sh/scripts, concurrency, env hygiene, and exit cleanup.
