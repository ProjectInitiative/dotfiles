#!/usr/bin/env bash
# slu-gpu-unload-test.sh — does the GPU draw the ~1.1 W s2idle gap?
#
# Stops the display manager, measures s2idle with nvidia loaded, unloads the
# nvidia modules, measures again, reloads and restarts the display manager.
#
#   sudo bash ~/dotfiles/scripts/slu-gpu-unload-test.sh
#   (or ~/slu-gpu-test.sh, which runs it as a system unit so it survives
#    the session going away)
#
# Results: /home/kylepzak/slu-gpu-unload-test.txt (persistent).
set -u

# systemd-run units get a minimal PATH; add the system + user profiles.
export PATH=/run/current-system/sw/bin:/home/kylepzak/.nix-profile/bin:/run/wrappers/bin:$PATH

OUT=${SLU_TEST_OUT:-/home/kylepzak/slu-gpu-unload-test.txt}
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT"; sync; }

restore() {
    if systemctl is-active --quiet display-manager; then
        return
    fi
    log "-- restoring display manager"
    systemctl start display-manager 2>&1 | tee -a "$OUT" || true
}
trap restore EXIT

log "== SLU GPU unload test $(date -Is) =="
log "ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null)"

# NOTE: 'systemctl isolate multi-user.target' would stop this transient unit
# too (isolate stops everything not wanted by the target).  Stop only the
# display manager instead.
log "-- stopping display-manager"
systemctl stop display-manager 2>&1 | tee -a "$OUT" || log "stop display-manager failed"
sleep 3

log "-- baseline: nvidia loaded, desktop stopped (sleep 2-5 min, wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"
log "runtime_status=$(cat /sys/bus/pci/devices/000f:01:00.0/power/runtime_status 2>/dev/null)"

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

log "-- test: nvidia unloaded — suspending again in 10 s (wake with power/lid)"
sleep 10
log "-- test: nvidia unloaded (sleep 2-5 min, wake)"
bash /home/kylepzak/slu-sleep-watts.sh 2>&1 | tee -a "$OUT"
log "gpu pci power_state=$(cat /sys/bus/pci/devices/000f:01:00.0/power_state 2>/dev/null)"

log "-- reloading nvidia"
for m in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
    modprobe "$m" 2>&1 | tee -a "$OUT"
done
log "== done $(date -Is) — results in $OUT =="
sync
