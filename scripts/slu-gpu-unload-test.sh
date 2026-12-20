#!/usr/bin/env bash
# slu-gpu-unload-test.sh — does the GPU draw the ~1.1 W s2idle gap?
#
# Run as root from a text console (or a shell that survives the desktop
# stopping).  Stops GNOME, measures s2idle with the nvidia driver loaded,
# unloads it, measures again, then reloads and restores GDM.
#
#   sudo bash ~/dotfiles/scripts/slu-gpu-unload-test.sh
#
# Results: /home/kylepzak/slu-gpu-unload-test.txt (persistent).
set -u

OUT=${SLU_TEST_OUT:-/home/kylepzak/slu-gpu-unload-test.txt}
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT"; sync; }

log "== SLU GPU unload test $(date -Is) =="
log "ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null)"

log "-- stopping graphical session"
systemctl isolate multi-user.target || log "isolate multi-user failed"
sleep 3

log "-- baseline: nvidia loaded, desktop stopped (sleep 2-5 min, wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"
cat /sys/bus/pci/devices/000f:01:00.0/power/runtime_status 2>/dev/null | tee -a "$OUT"

log "-- unloading nvidia"
for m in nvidia_drm nvidia_modeset nvidia_uvm nvidia; do
    modprobe -r "$m" 2>&1 | tee -a "$OUT"
done
if lsmod | grep -qE '^nvidia'; then
    log "WARNING: nvidia still loaded:"
    lsmod | grep -E '^nvidia' | tee -a "$OUT"
else
    log "nvidia unloaded"
fi

log "-- test: nvidia unloaded (sleep 2-5 min, wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"
log "gpu pci power_state=$(cat /sys/bus/pci/devices/000f:01:00.0/power_state 2>/dev/null)"

log "-- reloading nvidia"
for m in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
    modprobe "$m" 2>&1 | tee -a "$OUT"
done
log "-- restoring graphical session"
systemctl isolate graphical.target || log "isolate graphical failed"
log "== done $(date -Is) — results in $OUT =="
sync
