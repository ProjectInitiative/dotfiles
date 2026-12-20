#!/usr/bin/env bash
# slu-devices-off-test.sh — kitchen-sink: unload every non-essential device
# driver (nvidia, audio/soundwire, camera, SD, wifi/BT) with the display
# manager stopped, then measure s2idle.  If the watts don't move, the gap is
# not device power (it's the SoC/SCPSYS/DRAM/panel floor).
# Run:  ~/slu-devices-off.sh   (wrapper, systemd unit)
# Log:  /home/kylepzak/slu-devices-off-test.txt
set -u
export PATH=/run/current-system/sw/bin:/home/kylepzak/.nix-profile/bin:/run/wrappers/bin:$PATH
OUT=/home/kylepzak/slu-devices-off-test.txt
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT"; sync; }

AUDIO="snd_soc_rt1320_sdw snd_soc_rt721_sdca mt8901_acp_sdw_legacy_mach snd_hda_codec_tegrahdmi snd_hda_codec_hdmi snd_hda_acpi snd_sof_mt8901 snd_soc_sdw_utils snd_soc_sdca snd_soc_mt8901_afe snd_soc_mtk_common snd_soc_rt_sdw_common soundwire_mtk soundwire_generic_allocation soundwire_bus regmap_sdw_mbq regmap_sdw snd_soc_core snd_pcm_dmaengine snd_compress snd_pcm snd_timer snd_seq_dummy snd_hrtimer snd_seq snd_seq_device snd_hda_codec snd_hda_core snd"
CAMERA="surface_ultra_cam surface_ccu_boot"
SD="rtsx_pci_sdmmc rtsx_pci"
WIFI="mt7925e btusb mt7925_common mt792x_lib mt76_connac_lib mt76 btmtk btrtl"
NVIDIA="nvidia_drm nvidia_modeset nvidia_uvm nvidia"
ALL="$NVIDIA $AUDIO $CAMERA $SD $WIFI"

restore() {
    log "-- restoring"
    modprobe -a $ALL 2>/dev/null
    systemctl start display-manager 2>/dev/null
}
trap restore EXIT

measure() {
    local label=$1 attempt out wall
    for attempt in 1 2 3; do
        log "-- $label — attempt $attempt: suspending (leave asleep >=2 min, then wake)"
        out=$(bash /home/kylepzak/slu-sleep-watts.sh 2>&1)
        printf '%s\n' "$out" | tee -a "$OUT"
        wall=$(printf '%s\n' "$out" | sed -n 's/^wall=\([0-9][0-9]*\)s.*/\1/p' | tail -1)
        [ -n "${wall:-}" ] && [ "$wall" -ge 120 ] && return 0
        log "   too short (wall=${wall:-?}s) — retrying"
        sleep 5
    done
}

log "== SLU devices-off test $(date -Is) =="
log "-- stopping display-manager"
systemctl stop display-manager 2>&1 | tee -a "$OUT"
sleep 3

log "-- unloading nvidia / audio / camera / sd / wifi-bt"
for m in $ALL; do
    modprobe -r "$m" 2>/dev/null || true
done
log "still loaded: $(lsmod | awk 'NR>1{print $1}' | grep -E '^(nvidia|snd|soundwire|surface_ultra_cam|rtsx|mt7925|btusb|btmtk|btrtl)' | tr '\n' ' ')"

measure "all devices off"
log "== done $(date -Is) — $OUT =="
