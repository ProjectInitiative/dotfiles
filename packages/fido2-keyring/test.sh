#!/usr/bin/env bash
# Smoke test for fido2-keyring using fake age/plugin/fido2-token binaries.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="${FIDO2_KEYRING_BIN:-$HERE/fido2-keyring}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export PASSAGE_DIR="$work/passage"
export PASSAGE_STORE_DIR="$work/passage/store"
export PASSAGE_IDENTITIES_FILE="$work/passage/identities"

mkdir -p "$work/fakebin"
cat > "$work/fakebin/fido2-token" <<'EOF'
#!/usr/bin/env bash
cat <<LIST
/dev/hidraw1: vendor=0x1050, product=0x0407 (Yubico YubiKey OTP+FIDO+CCID)
pcsc://slot0: vendor=0x0000, product=0x0000 (PC/SC Yubico YubiKey OTP+FIDO+CCID 00 00)
LIST
EOF
chmod +x "$work/fakebin/fido2-token"

# Fake plugin: emits deterministic identity + pubkey from counter file.
echo 0 > "$work/ctr"
cat > "$work/fakebin/age-plugin-fido2-hmac" <<EOF
#!/usr/bin/env bash
echo "PLUGIN_TOKEN=\${FIDO2_TOKEN:-unset}" >> "$work/token.log"
n=\$(cat "$work/ctr"); n=\$((n + 1)); echo "\$n" > "$work/ctr"
printf '# created: test\n# public key: age1testkey%058d\nAGE-PLUGIN-FIDO2-HMAC-FAKE%d\n' "\$n" "\$n"
EOF
chmod +x "$work/fakebin/age-plugin-fido2-hmac"

# Fake age: records -r recipients in header, echoes payload back on -d.
cat > "$work/fakebin/age" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "-e" ]; then
  shift; recs=""; out=""
  while [ "\$#" -gt 0 ]; do
    case "\$1" in
      -r) recs="\$recs \$2"; shift 2 ;;
      -o) out="\$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  { printf 'RECIPS:%s\n' "\$recs"; cat; } > "\$out"
elif [ "\$1" = "-d" ]; then
  echo "AGE_TOKEN=\${FIDO2_TOKEN:-unset}" >> "$work/token.log"
  shift; file=""
  while [ "\$#" -gt 0 ]; do
    case "\$1" in
      -i) shift 2 ;;
      *) file="\$1"; shift ;;
    esac
  done
  sed '1d' "\$file"
else
  exit 1
fi
EOF
chmod +x "$work/fakebin/age"

export FIDO2_KEYRING_AGE_BIN="$work/fakebin/age"
export FIDO2_KEYRING_PLUGIN_BIN="$work/fakebin/age-plugin-fido2-hmac"
export FIDO2_KEYRING_TOKEN_BIN="$work/fakebin/fido2-token"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# 1. Add primary key (auto-picks /dev/hidraw1)
"$BIN" add primary >/dev/null 2>&1 || fail "add primary"
grep -q "PLUGIN_TOKEN=/dev/hidraw1" "$work/token.log" || fail "hidraw1 not auto-selected"
pass "add primary auto-selects /dev/hidraw1"

# 2. Store entry with stdin (no touch)
printf 'user@example.invalid\nsupersecret\n' | "$BIN" set bitwarden/credentials >/dev/null 2>&1 || fail "set"
grep -q "age1testkey0000000000000000000000000000000000000000000000000000000001" "$PASSAGE_STORE_DIR/bitwarden/credentials.age" || fail "primary recipient missing"
pass "set encrypts to enrolled recipient"

# 3. Get entry
got="$("$BIN" get bitwarden/credentials)"
[ "$got" = $'user@example.invalid\nsupersecret' ] || fail "get mismatch: $got"
grep -q "AGE_TOKEN=/dev/hidraw1" "$work/token.log" || fail "get did not auto-select /dev/hidraw1"
pass "get decrypts cleanly and auto-selects /dev/hidraw1"

# 4. Add second key (backup) -> re-encrypts existing entry to BOTH keys
"$BIN" add backup >/dev/null 2>&1 || fail "add backup"
ls_out="$("$BIN" ls)"
echo "$ls_out" | grep -q "primary" && echo "$ls_out" | grep -q "backup" || fail "ls missing labels: $ls_out"
grep -q "age1testkey.*01.*age1testkey.*02" "$PASSAGE_STORE_DIR/bitwarden/credentials.age" || fail "entry not re-encrypted to both keys"
pass "add backup re-encrypts existing entries to both keys"

# 5. Remove primary -> entry re-encrypted to backup only; refuse removing last
"$BIN" rm primary >/dev/null 2>&1 || fail "rm primary"
grep -q "age1testkey.*01" "$PASSAGE_STORE_DIR/bitwarden/credentials.age" && fail "removed key still in ciphertext"
grep -q "age1testkey.*02" "$PASSAGE_STORE_DIR/bitwarden/credentials.age" || fail "backup key lost from ciphertext"
if "$BIN" rm backup >/dev/null 2>&1; then fail "should refuse removing last key"; fi
pass "rm primary re-encrypts to backup only and protects last key"

echo "ALL FIDO2-KEYRING TESTS PASSED"
