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

# One s2idle measurement; retried if the sleep was too short to mean anything
# (wall < 120 s is dominated by the ~10 s awake overhead).
measure() {
    local label=$1 attempt out wall
    for attempt in 1 2 3; do
        log "-- $label — attempt $attempt: suspending now (leave asleep >=2 min, then wake)"
        out=$(bash /home/kylepzak/slu-sleep-watts.sh 2>&1)
        printf '%s\n' "$out" | tee -a "$OUT"
        wall=$(printf '%s\n' "$out" | sed -n 's/^wall=\([0-9][0-9]*\)s.*/\1/p' | tail -1)
        if [ -n "${wall:-}" ] && [ "$wall" -ge 120 ]; then
            return 0
        fi
        log "   too short (wall=${wall:-?}s) — retrying"
        sleep 5
    done
    log "   WARNING: no sleep >= 120 s after 3 attempts"
    return 1
}

log "== SLU GPU unload test $(date -Is) =="
log "ac_online=$(cat /sys/class/power_supply/ADP1/online 2>/dev/null)"

# NOTE: 'systemctl isolate multi-user.target' would stop this transient unit
# too (isolate stops everything not wanted by the target).  Stop only the
# display manager instead.
log "-- stopping display-manager"
systemctl stop display-manager 2>&1 | tee -a "$OUT" || log "stop display-manager failed"
sleep 3

measure "baseline: nvidia loaded, desktop stopped"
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

sleep 5
measure "test: nvidia unloaded"
log "gpu pci power_state=$(cat /sys/bus/pci/devices/000f:01:00.0/power_state 2>/dev/null)"

log "-- reloading nvidia"
for m in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do
    modprobe "$m" 2>&1 | tee -a "$OUT"
done
log "== done $(date -Is) — results in $OUT =="
sync
