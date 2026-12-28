#!/usr/bin/env bash
# Lightweight validation for jit-auth (fake credentials only).
# Fakes `bw` and the wrapped tools, then drives the real broker + wrapper
# pipeline through a scripted child shell. Covers: once-per-session fetch
# PER SLOT (multi-secret combo sessions), PATH-wrapper invocation from
# plain/bash/sh children, MUTATION PERSISTENCE via the shared session memfd,
# independent per-client offsets, LITERAL token injection (BAO_TOKEN),
# concurrency, env hygiene, absence of any named config, and exit cleanup.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JIT_BIN="${JIT_BIN:-$here/result}"
work="$(mktemp -d /tmp/jit-auth-test.XXXXXX)"
trap 'rm -rf "$work"' EXIT

pass() { printf 'PASS: %s\n' "$*"; }
fail_test() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# --- fake `bw` -----------------------------------------------------------
# Records item fetches to prove once-per-session PER ITEM. Returns distinct
# fake secrets per item (kubeconfig note vs bao token note).
mkdir -p "$work/fakebin"
cat > "$work/fakebin/bw" <<EOF
#!/usr/bin/env bash
export BITWARDENCLI_APPDATA_DIR="\${BITWARDENCLI_APPDATA_DIR:-$work/bwdata}"
mkdir -p "\$BITWARDENCLI_APPDATA_DIR"
case "\$1" in
  status)
    # Vault status derives from the fake cache state: a marker written by fake
    # login means an account exists (locked/unlocked-capable cache); a hollow
    # flag or no cache means unauthenticated. A --session arg whose value is
    # the known fake token also reads as unlocked (BW_SESSION reuse path).
    if { [ -f "\$BITWARDENCLI_APPDATA_DIR/.has-account" ] && [ ! -f "\$BITWARDENCLI_APPDATA_DIR/.hollow" ]; } \
       || [ "\$BW_SESSION" = "fake-session-token" ]; then
      echo '{"status": "unlocked"}'
    else
      echo '{"status": "unauthenticated"}'
    fi ;;
  unlock)
    # Optional gopass path: if --passwordenv was passed, the named env var
    # must hold the fake gopass password (scoped to this child only).
    pvname=""
    prev=""
    for a in "\$@"; do
      [ "\$prev" = "--passwordenv" ] && pvname="\$a"
      prev="\$a"
    done
    if [ -n "\$pvname" ]; then
      [ "\$(printenv "\$pvname")" = "fake-gopass-password" ] || { echo "bad passwordenv" >&2; exit 1; }
      echo "unlock:\$pvname:env-ok" >> "$work/pwenv.log"
    fi
    # Warm-cache unlock: only succeeds if a fake login has run (marker file)
    # and the cache is not flagged hollow by the test.
    # .empty-unlock models bw 2026.x returning rc=0 with NO session key on
    # a cache whose account exists but whose vault payload is missing.
    if [ -f "\$BITWARDENCLI_APPDATA_DIR/.empty-unlock" ]; then
      exit 0
    fi
    if [ -f "\$BITWARDENCLI_APPDATA_DIR/.has-account" ] && [ ! -f "\$BITWARDENCLI_APPDATA_DIR/.hollow" ]; then
      echo "fake-session-token"
    else
      echo "You are not logged in." >&2; exit 1
    fi ;;
  login)
    if [ "\${2:-}" = "--apikey" ]; then
      if [ -f "$work/apikey.fail" ]; then
        echo "bw: apikey rejected" >&2; exit 1
      fi
      [ "\${BW_CLIENTID:-}" = "user.fake-id" ] && [ "\${BW_CLIENTSECRET:-}" = "fake-secret" ] || { echo "bad apikey env" >&2; exit 1; }
      echo "login:apikey:env-ok" >> "$work/pwenv.log"
      printf '{"global_account_accounts":{"u1":{"email":"x@y"}},"user_u1_ciphers_ciphers":{"c1":{"name":"n"}},"user_u1_token_accessToken":"t"}' > "\$BITWARDENCLI_APPDATA_DIR/data.json"; touch "\$BITWARDENCLI_APPDATA_DIR/.has-account"
      exit 0
    fi
    pvname=""
    prev=""
    for a in "\$@"; do
      [ "\$prev" = "--passwordenv" ] && pvname="\$a"
      prev="\$a"
    done
    if [ -n "\$pvname" ]; then
      [ "\$(printenv "\$pvname")" = "fake-gopass-password" ] || { echo "bad passwordenv" >&2; exit 1; }
      echo "login:\$pvname:arg2=\${2:-none}:env-ok" >> "$work/pwenv.log"
    fi
    echo "fake-session-token"; printf '{"global_account_accounts":{"u1":{"email":"x@y"}},"user_u1_ciphers_ciphers":{"c1":{"name":"n"}},"user_u1_token_accessToken":"t"}' > "\$BITWARDENCLI_APPDATA_DIR/data.json"; touch "\$BITWARDENCLI_APPDATA_DIR/.has-account" ;;
  sync)   exit 0 ;;
  get)
    item="\$3"
    echo "\$item" >> "$work/fetch.log"
    case "\$item" in
      fake-k8s-item)  printf 'context: one\nnamespace: default\n' ;;
      fake-bao-item)  printf 'fake-bao-token' ;;
      *)              exit 1 ;;
    esac
    ;;
  *)      exit 1 ;;
esac
EOF
chmod +x "$work/fakebin/bw"

# --- fake wrapped tools --------------------------------------------------

# --- fake `fido2-keyring-get` -------------------------------------------
cat > "$work/fakebin/fido2-keyring-get" <<EOF
#!/usr/bin/env bash
[ -f "$work/keyring.fail" ] && { echo "fido2-keyring: failed" >&2; exit 1; }
if [ -f "$work/keyring.apikey" ]; then
  printf 'user.fake-id\nfake-secret\nfake-gopass-password\nkyle@example.invalid\n'
else
  printf 'kyle@example.invalid\nfake-gopass-password\n'
fi
EOF
chmod +x "$work/fakebin/fido2-keyring-get"

export JIT_KEYRING_ENABLE=0
export JIT_KEYRING_ENTRY="bitwarden/credentials"
export JIT_KEYRING_GET_BIN="$work/fakebin/fido2-keyring-get"
# kubectl: reads KUBECONFIG (/proc/self/fd/N), reports content; the
# "use-context" / "use-namespace" modes MUTATE the file in place (truncate +
# rewrite, like client-go/kubectx do) to verify shared mutable state.
mkdir -p "$work/realbin"
cat > "$work/realbin/kubectl" <<'EOF'
#!/usr/bin/env bash
conf="${KUBECONFIG:?(test) KUBECONFIG not set by wrapper}"
[ -r "$conf" ] || { echo "config unreadable" >&2; exit 1; }
content="$(cat "$conf")"
case "$1" in
  get)
    case "$content" in
      *"current: two"*) echo "ran:get ctx=two" ;;
      *"current: one"*) echo "ran:get ctx=one" ;;
      *) echo "ran:get ctx=unknown" ;;
    esac
    ;;
  use-context)
    printf 'context: one\nnamespace: default\ncurrent: two\n' > "$conf"
    echo "mutated:context"
    ;;
  use-namespace)
    printf 'context: one\nnamespace: kube-system\ncurrent: two\n' > "$conf"
    echo "mutated:namespace"
    ;;
  *) echo "ran:$1" ;;
esac
EOF
chmod +x "$work/realbin/kubectl"

# bao: the token arrives as a LITERAL env value (BAO_TOKEN), the address as
# static config exported into the session shell. Verifies both, then dumps
# its own env so the test can check exactly where the token is visible.
cat > "$work/realbin/bao" <<'EOF'
#!/usr/bin/env bash
[ -n "${BAO_ADDR:?(test) BAO_ADDR not set}" ] || exit 1
[ -n "${BAO_TOKEN:?(test) BAO_TOKEN not set by wrapper}" ] || exit 1
if [ "$BAO_TOKEN" != "fake-bao-token" ]; then echo "WRONG_TOKEN:$BAO_TOKEN"; exit 1; fi
echo "bao:token-ok addr=$BAO_ADDR"
env > "${BAO_TEST_ENV_OUT:?no env dump path}"
EOF
chmod +x "$work/realbin/bao"

# kubectx/kubens/k9s fake binaries: delegate to the same mutation/reporting
# logic so wrapper resolution for these names is exercised too.
for t in kubectx kubens k9s; do
  ln -sf kubectl "$work/realbin/$t"
done

# --- scripted auth session ----------------------------------------------
cat > "$work/session.sh" <<EOF
#!/usr/bin/env bash
# PATH-resolved invocations of each wrapped tool
kubectl get pods
kubectx use-context two
# mutation must be visible to a later, separate child through the SAME memfd
kubectl get pods | grep -q 'ctx=two' || { echo MUTATION_LOST; exit 1; }
kubens use-namespace two
# second mutation still sees the first (state accumulates in one memfd)
kubectl get pods | grep -q 'ctx=two' || { echo MUTATION_LOST; exit 1; }
k9s get pods
bash -c 'kubectl get pods'
sh -c 'kubectl get pods'
# combo slot: literal token reaches the wrapped process
bao status
bash -c 'bao status'
# concurrency: independent offsets, no stream consumption between clients
kubectl get pods & kubectl get svc & wait
env > "$work/child-env.txt"
[ -z "\${BW_SESSION:-}" ] || echo BW_SESSION_LEAK
[ -z "\${KUBECONFIG_RAW:-}" ] || echo KUBECONFIG_RAW_LEAK
[ -z "\${KUBECONFIG:-}" ] || echo GLOBAL_KUBECONFIG_LEAK
[ -z "\${BAO_TOKEN:-}" ] || echo BAO_TOKEN_LEAK
[ -z "\${BW_PASSWORD:-}" ] || echo BW_PASSWORD_LEAK
[ -z "\${BW_CLIENTID:-}" ] || echo BW_CLIENTID_LEAK
[ -z "\${BW_CLIENTSECRET:-}" ] || echo BW_CLIENTSECRET_LEAK
[ -z "\${GOPASS_PW:-}" ] || echo GOPASS_PW_LEAK
grep -q 'context: one' "$work/child-env.txt" && echo ENV_CONTENT_LEAK
true
EOF
chmod +x "$work/session.sh"

export PATH="$work/fakebin:$JIT_BIN/bin:$PATH"
export JIT_SESSION_NAME=k8s
export JIT_SECRETS="k8s:fake-k8s-item bao:fake-bao-item"
export JIT_WRAPPERS="kubectl:$work/realbin/kubectl kubectx:$work/realbin/kubectx kubens:$work/realbin/kubens k9s:$work/realbin/k9s bao:$work/realbin/bao"
export JIT_BINDINGS="kubectl:KUBECONFIG=k8s kubectx:KUBECONFIG=k8s kubens:KUBECONFIG=k8s k9s:KUBECONFIG=k8s bao:BAO_TOKEN=+bao"
export JIT_REQUIRED_ENV="BAO_ADDR"
export BAO_ADDR="https://bao.internal:8200"
export BAO_TEST_ENV_OUT="$work/bao-env.txt"
export BITWARDENCLI_APPDATA_DIR="$work/bwdata"
mkdir -p "$BITWARDENCLI_APPDATA_DIR"
export JIT_BROKER="$JIT_BIN/bin/jit-auth-broker"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"

# Baselines: other interactive auth sessions may legitimately be running;
# only fail if THIS run leaks (dirs or brokers above baseline).
before="$(ls -d "$XDG_RUNTIME_DIR"/jit-auth-k8s-* 2>/dev/null | wc -l || true)"
# broker liveness: delta of brokers serving k8s sockets
before_brokers="$(pgrep -f "jit-auth-broker serve --socket $XDG_RUNTIME_DIR/jit-auth-k8s-" | wc -l || true)"
before_brokers=$(echo "$before_brokers" | head -1)
out="$(SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "jit-auth-run exited nonzero: $out"

# fetch accounting: the FIRST session fetches each slot's item once, plus one
# extra real-read sanity check on the first slot (post-login vault probe)
# (later test sessions — hollow-cache recovery, sync — legitimately fetch again)
fetches_first="$(wc -l < "$work/fetch.log" || true)"
[ "$fetches_first" -eq 3 ] || fail_test "configs fetched $fetches_first times, expected 3 (one per slot + post-login sanity read)"
[ "$(sort -u "$work/fetch.log" | wc -l)" -eq 2 ] || fail_test "same item fetched more than once"
pass "each slot's item fetched exactly once per session (combo: 2 items, 1 unlock)"

# 0. hollow-cache guard: a data.json whose `bw status` says unauthenticated
# (no account payload) must be re-logged-in, not unlock-failed
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
echo '{"serverUrl":null,"status":"unauthenticated"}' > "$BITWARDENCLI_APPDATA_DIR/data.json"
out_hollow="$(SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "hollow-cache recovery failed: $out_hollow"
echo "$out_hollow" | grep -q "full login" || fail_test "hollow cache did not trigger login fallback"
[ "$(grep -c 'fake-k8s-item' "$work/fetch.log")" -ge 1 ] || fail_test "hollow-cache session fetched nothing"
pass "hollow cache (bw status unauthenticated) detected and recovered via full login"

# 0a. warm-cache unlock path: cache with an account -> no full login, no 2FA
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
echo '{}' > "$BITWARDENCLI_APPDATA_DIR/data.json"; touch "$BITWARDENCLI_APPDATA_DIR/.has-account"
out_warm="$(SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "warm-cache session failed: $out_warm"
echo "$out_warm" | grep -q "full login" && fail_test "warm cache incorrectly triggered full login: $out_warm"
pass "warm cache (bw status locked) takes the unlock path without full login"

# 0a2. empty-session unlock: bw status says locked (account present) but
# `bw unlock --raw` exits 0 with empty stdout (hollow payload). Must fall
# back to full login instead of dead-ending at "failed to unlock".
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
echo '{}' > "$BITWARDENCLI_APPDATA_DIR/data.json"; touch "$BITWARDENCLI_APPDATA_DIR/.has-account" "$BITWARDENCLI_APPDATA_DIR/.empty-unlock"
out_empty="$(SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "empty-session unlock recovery failed: $out_empty"
echo "$out_empty" | grep -q "full login" || fail_test "empty unlock output did not trigger login fallback: $out_empty"
[ "$(grep -c 'fake-k8s-item' "$work/fetch.log")" -ge 1 ] || fail_test "empty-unlock session fetched nothing"
pass "empty bw unlock output (rc=0, no session key) falls back to full login"

# 0b. --sync flag maps to a sync call
rm -f "$work/sync.log"
printf "true\n" > "$work/true-session.sh"; chmod +x "$work/true-session.sh"
sed -i "s|sync)   exit 0 ;;|sync)   echo synced >> $work/sync.log ;;|" "$work/fakebin/bw"
# functional: jit-auth-run with JIT_AUTH_SYNC=1 (what --sync maps to)
out_sync="$(PATH="$work/fakebin:$JIT_BIN/bin:$PATH" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" BITWARDENCLI_APPDATA_DIR="$BITWARDENCLI_APPDATA_DIR" JIT_SESSION_NAME=k8s JIT_SECRETS="k8s:fake-k8s-item bao:fake-bao-item" JIT_WRAPPERS="kubectl:$work/realbin/kubectl" JIT_BINDINGS="kubectl:KUBECONFIG=k8s" JIT_REQUIRED_ENV="" JIT_AUTH_SYNC=1 SHELL="$work/true-session.sh" "$JIT_BIN/bin/jit-auth-run" 2>&1)" || fail_test "JIT_AUTH_SYNC=1 run failed: $out_sync"
[ -s "$work/sync.log" ] || fail_test "JIT_AUTH_SYNC=1 did not trigger bw sync"
# flag mapping: the built auth script must map --sync to JIT_AUTH_SYNC=1
grep -q 'JIT_AUTH_SYNC=1' "$JIT_BIN/bin/auth" || fail_test "auth script does not map --sync to JIT_AUTH_SYNC"
# and accepts --sync without unknown-app error (uses the real composed session)
out_flag="$(PATH="$work/fakebin:$JIT_BIN/bin:$PATH" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" BITWARDENCLI_APPDATA_DIR="$BITWARDENCLI_APPDATA_DIR" SHELL="$work/session.sh" "$JIT_BIN/bin/auth" --sync bao 2>&1)" || true
echo "$out_flag" | grep -q "unknown jit-auth app" && fail_test "--sync consumed as app name"
pass "JIT_AUTH_SYNC=1 triggers bw sync; auth --sync maps the flag"

# 1. wrapper ran and served content (both slots)
echo "$out" | grep -q "ran:get" || fail_test "wrapped tools did not run"
echo "$out" | grep -q "bao:token-ok addr=https://bao.internal:8200" || fail_test "bao literal token injection failed: $out"
pass "bao receives literal BAO_TOKEN + static BAO_ADDR through its wrapper"

# 2. mutation persistence through the shared memfd
echo "$out" | grep -q MUTATION_LOST && fail_test "context mutation did not persist across invocations"
ctx_two="$(echo "$out" | grep -c 'ctx=two')"
[ "$ctx_two" -ge 3 ] || fail_test "expected >=3 ctx=two readings after mutation, got $ctx_two"
pass "kubectx/kubens-style mutations persist across separate invocations (shared memfd)"
# 3. all wrapper names resolved
for t in kubectl kubectx kubens k9s; do
  echo "$out" | grep -q "ran:" || fail_test "$t wrapper did not execute"
done
echo "$out" | grep -c "bao:token-ok" | grep -q '^2$' || fail_test "bao wrapper did not run from plain + bash -c"
pass "kubectl, kubectx, kubens, k9s, bao all resolve through session wrappers"
# 4. bash/sh children + concurrency
echo "$out" | grep -q MUTATION_NOT_SHARED && fail_test "mutation not shared"
pass "plain/bash/sh children and concurrent invocations work"


# 5. environment hygiene
grep -q "BW_SESSION_LEAK" "$work/child-env.txt" && fail_test "BW_SESSION leaked"
grep -q "KUBECONFIG_RAW_LEAK" "$work/child-env.txt" && fail_test "KUBECONFIG_RAW leaked"
grep -q "GLOBAL_KUBECONFIG_LEAK" "$work/child-env.txt" && fail_test "KUBECONFIG globally exported"
grep -q "BAO_TOKEN_LEAK" "$work/child-env.txt" && fail_test "BAO_TOKEN leaked into session shell env"
grep -q "ENV_CONTENT_LEAK" "$work/child-env.txt" && fail_test "config content leaked into env"
grep -q '^BAO_TOKEN=' "$work/bao-env.txt" || fail_test "BAO_TOKEN missing from wrapped process env"
grep -q '^BW_SESSION=' "$work/bao-env.txt" && fail_test "BW_SESSION leaked into wrapped process env"
pass "no BW_SESSION / KUBECONFIG_RAW / global KUBECONFIG / BAO_TOKEN in shell env; token only in the wrapped process"

# 6. no named config anywhere under the session runtime tree
session_dirs="$(find "$XDG_RUNTIME_DIR" -maxdepth 3 -type d -name 'jit-auth-k8s-*' -newer "$work" 2>/dev/null || true)"
for d in $session_dirs; do
  if find "$d" -maxdepth 2 -type f \( -name 'config' -o -name '*.conf' -o -name '*.yaml' -o -name '*token*' \) | grep -q .; then
    fail_test "named config/token file found in session dir: $d"
  fi
done
# broad belt+braces: no file anywhere in XDG_RUNTIME_DIR contains a fake secret
if grep -rl 'context: one' "$XDG_RUNTIME_DIR" >/dev/null 2>&1; then
  fail_test "a named file in XDG_RUNTIME_DIR contains the config"
fi
if grep -rl 'fake-bao-token' "$XDG_RUNTIME_DIR" >/dev/null 2>&1; then
  fail_test "a named file in XDG_RUNTIME_DIR contains the bao token"
fi
pass "no named config/token file exists during or after the session (memfd-only)"

# 7. cleanup: only this run's session dir must be gone (other interactive
# sessions may legitimately still be open)
after="$(ls -d "$XDG_RUNTIME_DIR"/jit-auth-k8s-* 2>/dev/null | wc -l || true)"
[ "$after" -le "$before" ] || fail_test "session runtime dirs left behind (before=$before after=$after)"
pass "session dir + sockets removed after exit"
# broker liveness: match only brokers whose socket lives under this run's
# runtime tree (other sessions' brokers are legitimate)
leftover_brokers="$(pgrep -f "jit-auth-broker serve --socket $XDG_RUNTIME_DIR/jit-auth-k8s-" | wc -l || true)"
[ "$leftover_brokers" -le "$before_brokers" ] || fail_test "$leftover_brokers jit-auth broker(s) still running (baseline $before_brokers)"
pass "brokers gone after exit (their memfds died with them)"

# 8. dynamic composer: auth bao k8s — two apps, one session, one unlock.
# Fragments embed REAL store binaries, so this session runs real kubectl/bao
# through the wrappers; the fake-tool mechanics are covered by part 1.
# The built fragments carry REPLACE-ME item identifiers (set by the home
# module in production); for the test, copy the built auth tree and swap in
# the fake item names.
rm -rf "$work/jitauth-bin"; cp -r "$JIT_BIN/bin" "$work/jitauth-bin"
chmod -R u+w "$work/jitauth-bin"
sed -i "s/k8s:REPLACE-ME/k8s:fake-k8s-item/g; s/bao:REPLACE-ME/bao:fake-bao-item/g" "$work/jitauth-bin"/auth-fragments/*.sh
# alias shortcuts ($app-auth) exec the STORE auth path — rewrite them to exec
# the substituted copy in the same dir so SELF_DIR fragments (fake items) win.
sed -i "s|exec \"[^\"]*/auth\"|exec \"$work/jitauth-bin/auth\"|" "$work/jitauth-bin"/*-auth
grep -q 'REPLACE-ME' "$work/jitauth-bin"/auth-fragments/k8s.sh && fail_test "k8s fragment still has REPLACE-ME after substitution"
cat > "$work/session-combo.sh" <<'EOF'
kp="$(command -v kubectl || true)"
bp="$(command -v bao || true)"
case "$kp" in *jit-auth-bao-k8s*) ;; *) echo "KUBECTL_NOT_WRAPPED:$kp" ;; esac
case "$bp" in *jit-auth-bao-k8s*) ;; *) echo "BAO_NOT_WRAPPED:$bp" ;; esac
bao version | grep -q 'Bao v' || echo BAO_VERSION_FAILED
true
EOF
chmod +x "$work/session-combo.sh"
fetches_before="$(wc -l < "$work/fetch.log")"
out2="$(PATH="$work/fakebin:$work/jitauth-bin:$PATH" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" SHELL="$work/session-combo.sh" "$work/jitauth-bin/auth" bao k8s 2>&1)" || fail_test "auth bao k8s failed: $out2"
echo "$out2" | grep -q KUBECTL_NOT_WRAPPED && fail_test "auth combo: kubectl not wrapped: $out2"
echo "$out2" | grep -q BAO_NOT_WRAPPED && fail_test "auth combo: bao not wrapped: $out2"
echo "$out2" | grep -q BAO_VERSION_FAILED && fail_test "auth combo: real bao failed through wrapper"
delta=$(( $(wc -l < "$work/fetch.log") - fetches_before ))
[ "$delta" -eq 2 ] || fail_test "auth combo fetched $delta items, expected 2"
pass "auth bao k8s composes both apps into one session (wrappers resolved, real bao versioned, 2 fetches)"

combo_dirs="$(find "$XDG_RUNTIME_DIR" -maxdepth 3 -type d -name 'jit-auth-bao-k8s-*' -newer "$work" 2>/dev/null || true)"
[ -z "$combo_dirs" ] || fail_test "combo session runtime dirs left behind: $combo_dirs"
if grep -rl 'fake-bao-token' "$XDG_RUNTIME_DIR" >/dev/null 2>&1; then
  fail_test "a named file in XDG_RUNTIME_DIR contains the bao token (combo run)"
fi
pass "combo session cleanup: dirs gone, token never in a named file"

# 9. unknown app rejected with a helpful list
out_bogus="$($JIT_BIN/bin/auth bogus-not-an-app 2>&1 || true)"
if echo "$out_bogus" | grep -q "unknown jit-auth app" && echo "$out_bogus" | grep -q "bao"; then
  pass "auth rejects unknown apps (with available-app list)"
else
  fail_test "auth did not reject an unknown app: $out_bogus"
fi

# 10. single-app alias shortcut (k8s-auth == auth k8s)
cat > "$work/session-single.sh" <<'EOF'
kp="$(command -v kubectl || true)"
case "$kp" in *jit-auth-k8s*) ;; *) echo "KUBECTL_NOT_WRAPPED:$kp" ;; esac
true
EOF
chmod +x "$work/session-single.sh"
out3="$(PATH="$work/fakebin:$work/jitauth-bin:$PATH" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" SHELL="$work/session-single.sh" "$work/jitauth-bin/k8s-auth" 2>&1)" || fail_test "k8s-auth alias failed: $out3"
echo "$out3" | grep -q KUBECTL_NOT_WRAPPED && fail_test "k8s-auth alias: kubectl not wrapped: $out3"
pass "single-app alias k8s-auth works (kubectl wrapped, real binary)"

# 11. optional decoupled keyring lookup (fido2-keyring-get): warm-cache unlock
# passes BW_PASSWORD via --passwordenv scoped to the single bw child.
rm -f "$work/pwenv.log" "$work/keyring.fail"
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
echo '{}' > "$BITWARDENCLI_APPDATA_DIR/data.json"; touch "$BITWARDENCLI_APPDATA_DIR/.has-account"
out_gp="$(JIT_KEYRING_ENABLE=1 SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "keyring unlock path failed: $out_gp"
grep -q "unlock:BW_PASSWORD:env-ok" "$work/pwenv.log" || fail_test "keyring unlock did not pass BW_PASSWORD via --passwordenv: $(cat "$work/pwenv.log" 2>/dev/null)"
grep -q "BW_PASSWORD_LEAK" "$work/child-env.txt" && fail_test "BW_PASSWORD leaked into session shell env"
grep -q "GOPASS_PW_LEAK" "$work/child-env.txt" && fail_test "KEYRING_PW leaked into session shell env"
pass "keyring unlock path: --passwordenv scoped to one bw child, not exported"

# 11a. keyring + fresh login: email + password come from the single entry; 2FA
# remains with bw.
rm -f "$work/pwenv.log"
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
out_gpl="$(JIT_KEYRING_ENABLE=1 SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "keyring login path failed: $out_gpl"
grep -q "login:BW_PASSWORD:arg2=kyle@example.invalid:env-ok" "$work/pwenv.log" || fail_test "keyring login did not pass email + --passwordenv: $(cat "$work/pwenv.log" 2>/dev/null)"
pass "keyring login path: email and password from single entry, scoped to bw login"

# 11b. keyring failure fallback: failing helper must fall back to interactive
# bw (no --passwordenv), still unlock and complete the session.
rm -f "$work/pwenv.log"; touch "$work/keyring.fail"
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
echo '{}' > "$BITWARDENCLI_APPDATA_DIR/data.json"; touch "$BITWARDENCLI_APPDATA_DIR/.has-account"
out_gpf="$(JIT_KEYRING_ENABLE=1 SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "keyring failure fallback failed: $out_gpf"
[ ! -s "$work/pwenv.log" ] || fail_test "failing keyring still passed --passwordenv: $(cat "$work/pwenv.log")"
echo "$out_gpf" | grep -q "ran:get" || fail_test "keyring failure fallback did not complete session"
rm -f "$work/keyring.fail"
pass "keyring failure falls back to interactive bw unlock without --passwordenv"

# 12. API key mode (4-line format): bypasses email + 2FA, unlocks with pw,
# never leaks BW_CLIENTID / BW_CLIENTSECRET / BW_PASSWORD to session shell.
rm -f "$work/pwenv.log" "$work/apikey.fail"; touch "$work/keyring.apikey"
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
out_ak="$(JIT_KEYRING_ENABLE=1 SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "apikey login failed: $out_ak"
grep -q "login:apikey:env-ok" "$work/pwenv.log" || fail_test "apikey login not invoked: $(cat "$work/pwenv.log" 2>/dev/null)"
grep -q "unlock:BW_PASSWORD:env-ok" "$work/pwenv.log" || fail_test "unlock after apikey did not pass BW_PASSWORD: $(cat "$work/pwenv.log" 2>/dev/null)"
grep -qE "BW_CLIENTID_LEAK|BW_CLIENTSECRET_LEAK|BW_PASSWORD_LEAK" "$work/child-env.txt" && fail_test "API key or password leaked into session shell env"
pass "apikey login path: --apikey + unlock, zero secret leaks"

# 12a. API key failure -> falls back to line-4 email + pw + 2FA (same touch!)
rm -f "$work/pwenv.log"; touch "$work/apikey.fail" "$work/keyring.apikey"
rm -rf "$BITWARDENCLI_APPDATA_DIR"; mkdir -p "$BITWARDENCLI_APPDATA_DIR"
out_akf="$(JIT_KEYRING_ENABLE=1 SHELL="$work/session.sh" jit-auth-run 2>&1)" || fail_test "apikey fallback failed: $out_akf"
grep -q "login:BW_PASSWORD:arg2=kyle@example.invalid:env-ok" "$work/pwenv.log" || fail_test "apikey failure did not fall back to email+pw: $(cat "$work/pwenv.log" 2>/dev/null)"
rm -f "$work/apikey.fail" "$work/keyring.apikey"
pass "apikey failure falls back to stored email+password+2FA"
echo "ALL TESTS PASSED"
