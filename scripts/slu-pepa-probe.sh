#!/usr/bin/env bash
# Surface Laptop Ultra — bare-metal ACPI dump + PEPD _DSM "PEPA" TLV probe
#
# Run as root on the bare-metal SLU (surface-ultra host, Linux):
#   sudo bash ~/dotfiles/scripts/slu-pepa-probe.sh
#
# Why: nvpep.sys 2.30.0.0 fills its per-device 0xa8-byte SCMI command table from a TLV
# blob tagged "PEPA" (0x41504550) returned by an ACPI _DSM (FUN_140075d60 -> FUN_1400754b8
# -> FUN_140074bc8). The six command words for the IGPU rail transition are in that blob.
# This script dumps the Surface's ACPI tables, decompiles them, enumerates the \_SB.PEPD
# _DSM UUIDs, evaluates every (UUID, function) pair with ACPICA's acpiexec, and searches
# the results for the PEPA TLV. Everything lands in /tmp/slu-pepa/ for offline analysis.
#
# Options: --force   run even on a WSL kernel (mechanics test; WSL has no PEPD)
# Output:  /tmp/slu-pepa/{tables,dsl,out}/ + summary.txt
set -u

WORK="${WORK:-/tmp/slu-pepa}"
FORCE=0
for a in "$@"; do case "$a" in --force) FORCE=1 ;; esac; done

log() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [[ "$(uname -r)" == *microsoft* && $FORCE -eq 0 ]]; then
  die "WSL kernel detected — run this on bare-metal Linux (or pass --force to test mechanics)"
fi
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  die "run as root: sudo bash $0"
fi
[[ -d /sys/firmware/acpi/tables ]] || die "no /sys/firmware/acpi/tables"

have() { command -v "$1" >/dev/null 2>&1; }
run_iasl() {
  if have iasl; then iasl "$@"; else nix shell nixpkgs#acpica-tools -c iasl "$@"; fi
}
run_acpiexec() {
  if have acpiexec; then acpiexec "$@"; else nix shell nixpkgs#acpica-tools -c acpiexec "$@"; fi
}

mkdir -p "$WORK/tables" "$WORK/dsl" "$WORK/out"
SUMMARY="$WORK/summary.txt"
: > "$SUMMARY"
say() { log "$*"; printf '%s\n' "$*" >> "$SUMMARY"; }

say "== SLU PEPA probe $(date -u +%FT%TZ) =="
say "kernel: $(uname -r)   host: $(hostname)"

# ---- 1. dump tables -------------------------------------------------------
cp -a /sys/firmware/acpi/tables/. "$WORK/tables/" 2>/dev/null || true
if [[ -d /sys/firmware/acpi/tables/dynamic ]]; then
  cp -a /sys/firmware/acpi/tables/dynamic/. "$WORK/tables/" 2>/dev/null || true
fi
say "tables: $(ls "$WORK/tables" | tr '\n' ' ')"

# ---- 2. raw "PEPA" byte search --------------------------------------------
if grep -abo "PEPA" "$WORK"/tables/* > "$WORK/out/raw-pepa-hits.txt" 2>/dev/null; then
  say "RAW PEPA HIT(S):"
  cat "$WORK/out/raw-pepa-hits.txt" | tee -a "$SUMMARY"
else
  say "raw PEPA byte search: no hits (expected — payload is built by _DSM)"
fi

# ---- 3. decompile ---------------------------------------------------------
cp -a "$WORK"/tables/DSDT "$WORK"/tables/SSDT* "$WORK/dsl/" 2>/dev/null || true
shopt -s nullglob
for f in "$WORK"/dsl/DSDT "$WORK"/dsl/SSDT*; do
  [[ -f "$f" ]] || continue
  case "$f" in *.dsl) continue ;; esac
  ( cd "$WORK/dsl" && run_iasl -d "$(basename "$f")" >/dev/null 2>&1 ) || true
done
shopt -u nullglob
say "decompiled: $(ls "$WORK"/dsl/*.dsl 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')"

# ---- 4. find PEPD and its UUIDs, generate probe.asl ----------------------
python3 - "$WORK" <<'PY' || say "probe generation failed"
import re, sys, os, glob

work = sys.argv[1]
dsl_dir = os.path.join(work, 'dsl')
out_dir = os.path.join(work, 'out')

texts = {}
for p in glob.glob(os.path.join(dsl_dir, '*.dsl')):
    try:
        texts[os.path.basename(p)] = open(p, encoding='utf-8', errors='replace').read()
    except Exception:
        pass
alltext = '\n'.join(texts.values())

uuid_re = re.compile(r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')

def block_at(t, start):
    """Return the {...} block starting at the first { after start."""
    i = t.find('{', start)
    if i < 0:
        return ''
    depth = 0
    for j in range(i, len(t)):
        if t[j] == '{':
            depth += 1
        elif t[j] == '}':
            depth -= 1
            if depth == 0:
                return t[i:j+1]
    return t[i:]

pepd_block = ''
for name, t in texts.items():
    m = re.search(r'Device\s*\(\s*PEPD\s*\)', t)
    if m:
        pepd_block = block_at(t, m.start())
        print(f'PEPD device found in {name} ({len(pepd_block)} chars)')
        break

uuids = []
if pepd_block:
    uuids = sorted(set(u.lower() for u in uuid_re.findall(pepd_block)))
if not uuids:
    # fallback: UUIDs near a _DSM method anywhere in the tables
    for m in re.finditer(r'_DSM', alltext):
        chunk = alltext[max(0, m.start()-3000):m.start()+3000]
        uuids += [u.lower() for u in uuid_re.findall(chunk)]
    uuids = sorted(set(uuids))

# Some _DSM branches compare Arg0 against a raw 16-byte Buffer in big-endian
# byte order instead of ToUUID("..."): e.g. the 4th PEPD UUID
# 516bb664-f738-9133-c689-4fa2109179ab appears as
#   Buffer (0x10) { 0x51, 0x6B, 0xB6, 0x64, ... }
# ToUUID() would emit the bytes in the opposite order and never match, so
# these must be probed with the literal bytes.
raw_uuids = []
if pepd_block:
    for m in re.finditer(r'Buffer\s*\(0x10\)\s*\{(.*?)\}', pepd_block, re.S):
        bs = re.findall(r'0x([0-9A-Fa-f]{2})', m.group(1))
        if len(bs) >= 16:
            raw_uuids.append([int(b, 16) for b in bs[:16]])
# dedupe, keep order
seen_raw = set()
raw_uuids = [b for b in raw_uuids if not (tuple(b) in seen_raw or seen_raw.add(tuple(b)))]
if raw_uuids:
    print(f'{len(raw_uuids)} raw-buffer UUID(s):')
    for b in raw_uuids:
        h = ''.join(f'{x:02x}' for x in b)
        print('  raw ' + h + '  (ToUUID-form ' + h[6:8]+h[4:6]+h[2:4]+h[0:2] + '-' + h[10:12]+h[8:10] + '-' + h[14:16]+h[12:14] + '-' + h[16:20] + '-' + h[20:32] + ')')

if not uuids:
    print('NO PEPD / UUIDs found — skipping probe')
    open(os.path.join(out_dir, 'no-pepd.txt'), 'w').write('no PEPD device or UUIDs found\n')
    sys.exit(0)

print(f'{len(uuids)} UUID(s):')
for u in uuids:
    print('  ' + u)

lines = []
lines.append('DefinitionBlock ("", "SSDT", 2, "SLUPEP", "PRB", 0x00000001)')
lines.append('{')
lines.append('    External (\\_SB.PEPD, DeviceObj)')
lines.append('    External (\\_SB.PEPD._DSM, MethodObj)')
lines.append('')
probes = []
n = 0
for u in uuids:
    for func in range(0, 16):
        name = f'P{n:03d}'
        n += 1
        lines.append(f'    Method ({name}, 0, Serialized)')
        lines.append('    {')
        lines.append(f'        Return (\\_SB.PEPD._DSM (ToUUID ("{u}"), 1, {func}, Package () {{}}))')
        lines.append('    }')
        probes.append((name, u, func))
for b in raw_uuids:
    lit = ', '.join(f'0x{x:02X}' for x in b)
    tag = ''.join(f'{x:02x}' for x in b)
    for func in range(0, 16):
        name = f'P{n:03d}'
        n += 1
        lines.append(f'    Method ({name}, 0, Serialized)')
        lines.append('    {')
        lines.append(f'        Return (\\_SB.PEPD._DSM (Buffer (0x10) {{ {lit} }}, 1, {func}, Package () {{}}))')
        lines.append('    }')
        probes.append((name, 'raw:' + tag, func))
lines.append('}')
asl_path = os.path.join(dsl_dir, 'probe.asl')
open(asl_path, 'w').write('\n'.join(lines) + '\n')
print(f'wrote {asl_path} with {len(probes)} probes')

with open(os.path.join(out_dir, 'probe-map.txt'), 'w') as fh:
    for name, u, func in probes:
        fh.write(f'{name}  {u}  func={func}\n')
with open(os.path.join(out_dir, 'probe-commands.txt'), 'w') as fh:
    for name, u, func in probes:
        fh.write(f'evaluate \\{name}\n')
PY

# ---- 5. compile + run the probe ------------------------------------------
if [[ -f "$WORK/dsl/probe.asl" ]]; then
  ( cd "$WORK/dsl" && run_iasl -p probe probe.asl > "$WORK/out/probe-compile.txt" 2>&1 ) || true
  if [[ -f "$WORK/dsl/probe.aml" ]]; then
    TABLES=()
    for f in "$WORK"/dsl/DSDT "$WORK"/dsl/SSDT*; do
      [[ -f "$f" && "$f" != *.dsl && "$f" != *.asl && "$f" != *.aml ]] && TABLES+=("$f")
    done
    # acpiexec -b caps the command line at 1023 chars -> chunk the evaluate commands
    say "evaluating $(wc -l < "$WORK/out/probe-commands.txt") probes with acpiexec..."
    OUT="$WORK/out/acpiexec-probe.txt"
    : > "$OUT"
    CHUNK=""
    run_chunk() {
      [[ -n "$CHUNK" ]] || return 0
      ( cd "$WORK/dsl" && run_acpiexec -da -b "${CHUNK}quit" "${TABLES[@]}" probe.aml ) \
        >> "$OUT" 2>&1 || true
      CHUNK=""
    }
    while IFS= read -r cmd; do
      [[ -n "$cmd" ]] || continue
      # keep the -b string comfortably under the 1023-char limit ("quit" adds 5)
      if (( ${#CHUNK} + ${#cmd} + 6 > 1000 )); then run_chunk; fi
      CHUNK="${CHUNK}${cmd};"
    done < "$WORK/out/probe-commands.txt"
    run_chunk
    say "acpiexec output: $(wc -l < "$OUT") lines"
    if grep -q "PEPA" "$OUT"; then
      say "PEPA FOUND in acpiexec output:"
      grep -n -i "PEPA" "$OUT" | head -20 | tee -a "$SUMMARY"
    else
      say "no literal PEPA in acpiexec output — will need byte-level parse of the buffer dumps"
    fi
  else
    say "probe.asl did not compile (see out/probe-compile.txt)"
  fi
fi

# ---- 6. package -----------------------------------------------------------
say "work dir: $WORK"
say "next: tar czf /tmp/slu-pepa.tar.gz -C /tmp slu-pepa"
