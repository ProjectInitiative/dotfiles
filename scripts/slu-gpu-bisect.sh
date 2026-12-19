#!/usr/bin/env bash
# slu-gpu-bisect.sh — is the NVIDIA GPU the ~1.1 W s2idle gap?
#
# Run as root from a text console (Ctrl+Alt+F2, log in) — it stops the
# graphical session (kills the desktop/terminal), measures, and restores GDM:
#
#   sudo bash ~/dotfiles/scripts/slu-gpu-bisect.sh
#
# What it does:
#   1. systemctl isolate multi-user.target   (stop GNOME -> no GPU clients)
#   2. checks whether the GPU now runtime-suspends (RTD3; should be
#      runtime_status=suspended with patch 0014)
#   3. measures awake idle battery draw for 60 s (GPU in D3hot)
#   4. runs slu-sleep-watts.sh (suspend 2-5 min, wake) -> s2idle draw
#   5. systemctl isolate graphical.target    (restore the desktop)
#
# Output: /tmp/slu-gpu-bisect.txt and the console.
set -u

# Persistent output (NOT /tmp — tmpfs is wiped by a crash/reboot).
OUT=${SLU_BISECT_OUT:-/home/kylepzak/slu-gpu-bisect.txt}
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT"; sync; }

BAT=/sys/class/power_supply/BAT1/energy_now
GPU=/sys/bus/pci/devices/000f:01:00.0

log "== SLU GPU bisect $(date -Is) =="
log "ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null)"

log "-- stopping graphical session"
systemctl isolate multi-user.target || log "isolate multi-user failed"
sleep 3

log "-- nvidia state after stopping the desktop"
cat /proc/driver/nvidia/gpus/*/power 2>/dev/null | tee -a "$OUT"
log "runtime_status=$(cat $GPU/power/runtime_status 2>/dev/null) runtime_usage=$(cat $GPU/power/runtime_usage 2>/dev/null) runtime_suspended_time_ms=$(cat $GPU/power/runtime_suspended_time 2>/dev/null)"

log "-- awake idle draw (60 s, no desktop)"
e0=$(cat "$BAT"); t0=$(date +%s)
sleep 60
e1=$(cat "$BAT"); t1=$(date +%s)
dt=$((t1 - t0)); de=$(( (e0 - e1) / 1000 ))
log "awake_idle: wall=${dt}s energy_delta=${de}mWh avg=$(python3 -c "print(f'{${de}*3600/max(${dt},1)/1000:.2f}')")W"

log "-- s2idle measurement (sleep 2-5 min, then wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"

log "-- GPU state after resume"
log "runtime_status=$(cat $GPU/power/runtime_status 2>/dev/null) runtime_usage=$(cat $GPU/power/runtime_usage 2>/dev/null)"
sudo -n dmesg 2>/dev/null | grep -iE 'NVRM|D3hot|PCI PM' | tail -5 | tee -a "$OUT"

log "-- restoring graphical session"
systemctl isolate graphical.target || log "isolate graphical failed"
log "== done $(date -Is) — results in $OUT =="
sync
