#!/usr/bin/env bash
# slu-s2idle-audit.sh — what is still doing work while the machine is in s2idle?
#
# Takes a snapshot of everything observable, runs one slu-sleep-watts.sh cycle,
# snapshots again and diffs.  Results go to /home/kylepzak/slu-s2idle-audit.txt
# (persistent; /tmp is tmpfs and is wiped on crash/reboot).
#
#   sudo bash ~/dotfiles/scripts/slu-s2idle-audit.sh
#
# Optional: SLU_AUDIT_SLEEP_SECS (unused — slu-sleep-watts.sh suspends until wake)
set -u

OUT=${SLU_AUDIT_OUT:-/home/kylepzak/slu-s2idle-audit.txt}
# python3 is in the user's nix profile, not in root's PATH under sudo
PY=${PYTHON:-/home/kylepzak/.nix-profile/bin/python3}
[ -x "$PY" ] || PY=$(command -v python3)
SNAP=/run/slu-audit-snap          # tmpfs is fine: only live for this run
: > "$OUT"
rm -rf "$SNAP"; mkdir -p "$SNAP"
log() { printf '%s\n' "$*" | tee -a "$OUT"; sync; }

snapshot() {   # $1 = label (before|after)
    local d="$SNAP/$1"
    mkdir -p "$d"
    sudo -n cat /sys/kernel/debug/wakeup_sources > "$d/wakeup_sources" 2>/dev/null || true
    cat /proc/interrupts > "$d/interrupts" 2>/dev/null || true
    sudo -n dmesg > "$d/dmesg" 2>/dev/null || true
    cat /sys/power/suspend_stats/* > "$d/suspend_stats" 2>/dev/null || true
    "$PY" - "$d" <<'PY'
import glob, os, sys
d = sys.argv[1]
with open(os.path.join(d, 'cpuidle'), 'w') as fh:
    for cpu in sorted(glob.glob('/sys/devices/system/cpu/cpu[0-9]*/cpuidle')):
        c = os.path.basename(os.path.dirname(cpu))
        for st in sorted(glob.glob(cpu + '/state*')):
            name = open(st + '/name').read().strip() if os.path.exists(st + '/name') else '?'
            su = os.path.join(st, 's2idle', 'usage')
            stt = os.path.join(st, 's2idle', 'time')
            if os.path.exists(su):
                u = open(su).read().strip(); t = open(stt).read().strip()
                fh.write(f"{c} {name} s2idle_usage={u} s2idle_time={t}\n")
import subprocess
paths = subprocess.run(['find', '/sys/devices', '-name', 'runtime_status'],
                       capture_output=True, text=True).stdout.split()
with open(os.path.join(d, 'runtime'), 'w') as fh:
    for p in sorted(paths):
        try:
            fh.write(f"{p} {open(p).read().strip()}\n")
        except OSError:
            pass
PY
}

log "== SLU s2idle audit $(date -Is) =="
log "ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null) energy_now=$(cat /sys/class/power_supply/BAT1/energy_now 2>/dev/null)"
snapshot before
log "-- snapshot 'before' taken ($(find "$SNAP/before" -type f | wc -l) files)"

log "-- running slu-sleep-watts.sh (sleep 2-5 min, then wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"

snapshot after
log "-- snapshot 'after' taken"

log "-- diff: wakeup_sources (active_count / event_count deltas)"
"$PY" - "$SNAP" <<'PY' 2>&1 | tee -a "$OUT"
import sys, os
snap = sys.argv[1]
def load(name):
    rows = {}
    with open(os.path.join(snap, name, 'wakeup_sources')) as fh:
        for line in fh.read().splitlines()[1:]:
            p = line.split()
            if len(p) >= 4:
                try: rows[p[0]] = (int(p[1]), int(p[2]), int(p[3]))
                except ValueError: pass
    return rows
b, a = load('before'), load('after')
for k in sorted(set(b) | set(a)):
    bb = b.get(k, (0,0,0)); aa = a.get(k, (0,0,0))
    d = tuple(aa[i]-bb[i] for i in range(3))
    if any(d):
        print(f"  {k:24s} active +{d[0]:6d}  events +{d[1]:6d}  wakeups +{d[2]:6d}  (was {bb[0]}/{bb[1]}/{bb[2]})")
PY

log "-- diff: /proc/interrupts (IRQs that fired during the cycle)"
"$PY" - "$SNAP" <<'PY' 2>&1 | tee -a "$OUT"
import sys, os
snap = sys.argv[1]
def load(name):
    rows = {}
    with open(os.path.join(snap, name, 'interrupts')) as fh:
        for line in fh.read().splitlines()[1:]:
            p = line.split()
            if not p or not p[0].endswith(':'): continue
            irq = p[0][:-1]
            nums = [int(x) for x in p[1:] if x.isdigit()]
            if nums: rows[irq] = (sum(nums), ' '.join(p[len(nums)+1:])[:60])
    return rows
b, a = load('before'), load('after')
tot = 0
for k in sorted(set(b) | set(a), key=lambda x: (not x.isdigit(), int(x) if x.isdigit() else 0)):
    bb = b.get(k, (0, ''))[0]; aa = a.get(k, (0, ''))[0]
    if aa - bb:
        tot += aa - bb
        print(f"  irq {k:>4s} +{aa-bb:<8d} {a.get(k, b.get(k))[1]}")
print(f"  total IRQ count delta: {tot}")
PY

log "-- diff: cpuidle s2idle usage/time"
"$PY" - "$SNAP" <<'PY' 2>&1 | tee -a "$OUT"
import sys, os
snap = sys.argv[1]
def load(name):
    rows = {}
    with open(os.path.join(snap, name, 'cpuidle')) as fh:
        for line in fh.read().splitlines():
            p = line.split()
            if len(p) >= 4:
                rows[(p[0], p[1])] = (int(p[2].split('=')[1]), int(p[3].split('=')[1]))
    return rows
b, a = load('before'), load('after')
for k in sorted(set(b) | set(a)):
    bb = b.get(k, (0,0)); aa = a.get(k, (0,0))
    if aa != bb:
        print(f"  {k[0]:6s} {k[1]:6s} usage {bb[0]}->{aa[0]}  time {bb[1]}->{aa[1]} (delta {aa[1]-bb[1]} us)")
PY

log "-- diff: device runtime_status (changed)"
"$PY" - "$SNAP" <<'PY' 2>&1 | tee -a "$OUT"
import sys, os
snap = sys.argv[1]
def load(name):
    rows = {}
    with open(os.path.join(snap, name, 'runtime')) as fh:
        for line in fh.read().splitlines():
            p = line.split()
            if len(p) == 2: rows[p[0]] = p[1]
    return rows
b, a = load('before'), load('after')
ch = [(k, b[k], a[k]) for k in sorted(set(b) & set(a)) if b[k] != a[k]]
if not ch: print("  (no runtime_status changes)")
for k, x, y in ch[:80]: print(f"  {k}  {x} -> {y}")
if len(ch) > 80: print(f"  ... {len(ch)-80} more")
PY

log "-- new dmesg lines during the cycle (filtered)"
"$PY" - "$SNAP" <<'PY' 2>&1 | tee -a "$OUT"
import sys, os
snap = sys.argv[1]
b = open(os.path.join(snap, 'before', 'dmesg')).read().splitlines()
a = open(os.path.join(snap, 'after', 'dmesg')).read().splitlines()
bs = set(b)
new = [l for l in a if l not in bs]
skip = ('Timekeeping suspended', 'PM: suspend', 'PM: resume', 'Freezing', 'OOM killer',
        'Filesystems sync', 'printk: Suspending', 'GFP mask', 'PM: noirq', 'PM: late',
        'PM: start suspend', 'PM: Triggering wakeup', 'mtk-eint-debug')
for l in new:
    if not any(s in l for s in skip):
        print("  " + l[:200])
print(f"  ({len(new)} new dmesg lines total, {sum(1 for l in new if not any(s in l for s in skip))} shown)")
PY

log "-- suspend_stats"
cat "$SNAP/after/suspend_stats" | head -20 | tee -a "$OUT"

log "== done $(date -Is) — results in $OUT =="
sync
