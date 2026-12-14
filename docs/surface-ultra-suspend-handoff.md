# Surface Laptop Ultra (N1X) — s2idle suspend investigation HANDOFF

**Date**: 2026-12-14
**Status**: sleep is NOT yet stable. Kernel-side wake sources are solved; a
userspace re-suspend loop remains, caused by something calling
`org.freedesktop.login1.Manager.SuspendWithFlags` ~6-15 s after every resume.
The caller is almost certainly the in-mutter power plugin, but its exact
decision reason is not yet proven.

This doc is the full handoff. Read it top to bottom before touching anything.

---

## 1. Machine / platform quick facts

- Microsoft Surface Laptop Ultra (SKU `Surface_Laptop_Ultra_2115`), UEFI 8.29.0
- NVIDIA GB10 / MediaTek MT8901 SoC, aarch64, NixOS 26.05, kernel 7.3.8 + the
  `nixos-on-arm` MT8901 patch series 0010-0018 + 0020
- nixos-on-arm local checkout: `/home/kylepzak/development/nixos-on-arm`
- dotfiles: `/home/kylepzak/dotfiles` (flake host; system = `surface-ultra`)
- keel (project records): `/home/kylepzak/development/keel`
- Kernel wake-IRQ map (EINT numbers are MT8901 external interrupts):
  - IRQ 137 = EINT 95 = lid ACPI event (legitimate wake source)
  - IRQ 93  = EINT 46 = power button (MSHW0040; deliberately NOT vetoed)
  - IRQ 78  = EINT 31 = touchpad (MSHW0734) — vetoed from wake
  - IRQ 181 = EINT 139 = keyboard (MSHW0794) — vetoed from wake
  - IRQ 303 = GTDT always-on timer (n1x_wake_timer module, 2 h period)
- Sleep state: s2idle only (`mem_sleep_default=s2idle`). Firmware has no S3.

## 2. Current deployed state (verified live 2026-12-14)

- dotfiles main: `0cda5a1` (flake.lock pins nixos-on-arm `9aee7e2`)
- nixos-on-arm main: `a06141f`
- Booted kernel: `1pw8mfmg` (0020 v4: EINT wake veto + debug prints)
- Booted system: `8r57f26p` (has `slu-flap-watch.service`, `button.lid_init_state=open`)
- `/proc/cmdline` contains `button.lid_init_state=open` ✓
- Live gsettings (user kylepzak):
  `power-button-action = 'interactive'` (set live on Dec 10; persisted in
  home-manager dconf at dotfiles commit `967c6b1`)
- `slu-flap-watch.service`: **active** — writes `/var/log/slu-flap.log`
  (1.6 MB), survives hard resets. KEEP until the flap is fixed.
- thermald, EPP bridge, flap-watch: all active.

## 3. What is SOLVED (verified with evidence)

### 3.1 Kernel EINT wake_mask re-arm — SOLVED (0020 v4)
The MT8901 EINT controller writes `wake_mask` to hardware at every
`mtk_eint_do_suspend`. Original bug: bits armed at IRQ-request time stayed in
the software `wake_mask` copy (device `power/wakeup=disabled` never calls
`irq_set_wake`), so touchpad/keyboard/button re-woke the SoC ~1 s into every
s2idle. Two prior attempts failed (patch never registered in
`slu-patches.nix`; corrupt hunk that replaced `mtk_eint_get_mask`'s header).
**0020 v4 works**: `mtk_eint_irq_set_wake` VETOES arming any EINT in the SoC
wake-disable list; runtime logs prove the mask is clean at suspend
(`suspend wake_mask[2][0]=0x00000002` = lid only; `31 VETOED`, `139 VETOED`).
Power button (46) is deliberately NOT vetoed — all its wakes were real
presses (logind logged "Power key pressed short"), and button wake is wanted.
Patch: `packages/surface-ultra/kernel-patches/0020-n1x-mt8901-eint-wake-disable.patch`
(still contains temporary `pr_info` "mtk-eint-debug" lines — REMOVE once done;
see §7).

### 3.2 Kernel sleeps are long and stable
Post-veto boots show 5.5 min and 17 min uninterrupted s2idle stretches with
clean mask. No kernel-side flapping remains. Every observed wake is a real
lid event (137), a real button press (93), or the userspace re-suspend loop.

### 3.3 RTC clock artifact — explained (not yet fixed, cosmetic)
Firmware/EC writes the RTC as LOCAL time; Linux reads UTC, so every boot
starts ~6 h slow until NTP corrects (~2 min in). This produced phantom
"6 h sleeps" in journals and boot-list weirdness. Candidate fix (NOT applied):
`time.hardwareClockInLocalTime = true` in the SLU or host config.

### 3.4 Our own sleep hook failing — FIXED
`sleep-actions.service` failed on every open-lid suspend (`set -e` + trailing
`grep -qs closed ... && { ... }` → grep exit 1). Fixed with `|| true`
(nixos-on-arm `a06141f`). Cosmetic; behavior unchanged.

### 3.5 Lid-open event loss — mitigated
The lid-open input event is swallowed while userspace is frozen in s2idle.
`button.lid_init_state=open` (kernel cmdline, applied) makes the ACPI button
driver re-report the state at resume; logind now logs "Lid opened."
correctly. This alone did NOT stop the re-suspend loop (see §4) — the
re-suspend continued even when logind saw the lid open.

## 4. What is STILL BROKEN: the userspace re-suspend loop

### Symptom
Every wake (button or lid) is followed ~6-15 s later by an automatic
re-suspend. User experience: wake → flash → asleep → wake → flash → asleep…
until hard reset. Between re-suspends, gnome-shell is alive.

### Hard evidence (from /var/log/slu-flap.log, dbus-monitor trap)
```
DBUS-SUSPEND-CALLER ... member=SuspendWithFlags sender=:1.1457 (16:19:54)
DBUS-SUSPEND-CALLER ... sender=:1.1478 (16:20:01)
DBUS-SUSPEND-CALLER ... sender=:1.1501 (16:20:16) ... etc
```
- The method is `org.freedesktop.login1.Manager.SuspendWithFlags`.
- `SuspendWithFlags` exists only in libmutter (grep of the GNOME closure:
  `/nix/store/bhjh1vjkh044m5fmq7nnggyrsk61i3iy-mutter-50.5/lib/libmutter-18.so`
  is the ONLY binary referencing it). gnome-settings-daemon 50.1's gsd-power
  does NOT contain it — **the power plugin moved into mutter/gnome-shell**.
- Each call comes from a DIFFERENT unique D-Bus name (:1.1457 → :1.1478 →
  …), i.e. fresh connections each cycle. NOTE: gnome-shell[4633] (the user
  session shell) did NOT die during the flap — the Xwayland child processes
  restart instead (known "graphical resets" chain). So either the shell's
  system-bus connection is recreated per resume, or the caller is another
  mutter instance (GDM greeter?).
- The watcher FAILED to resolve sender → PID (busctl not in the service
  PATH — busctl ships with systemd, not util-linux; my packaging miss).
  The `DBUS-SUSPEND-CALLER` lines have empty info fields. FIX THE WATCHER
  FIRST (see §7) — resolving the sender PID/process is the single most
  valuable next data point.
- Dec 10 evening: re-suspends CONTINUED after `power-button-action='interactive'`
  was set live (calls at 17:00:47, 17:01:03, 17:01:11, 17:01:25, 17:01:40).
  So the queued-power-key-press theory is NOT the whole story — the caller
  suspends even with the button action set to interactive. Possibilities:
  the running shell didn't pick up the gsettings change (dconf notify
  missed / plugin caches), or the trigger isn't the button event at all.

### Ruled out (with evidence)
- Kernel EINT wakes (veto verified in mask dumps)
- logind lid handling: logind logged "Lid opened." and did NOT log "Lid
  closed" before the re-suspends (no HandleLidSwitch trigger)
- GNOME auto-suspend: user session settings are AC=nothing, battery=900 s;
  machine on AC, battery 100% full, UPower warning-level none
- UPower stale lid state: `LidIsClosed=false`, `OnBattery=false` (checked live)
- nvidia-sleep.sh VT dance: nvidia-suspend/resume services are masked, no
  chvt/VT evidence in journals
- gnome-shell crash: the user shell PID stayed alive through the flap

### Known upstream context (searched 2026-12-10)
- systemd #39259 "After an auto-suspend, the system is self suspended twice
  more" — comment says NOT a systemd bug but gsd-power + nvidia-sleep.sh
  (nvidia-sleep.sh chvt's to console during suspend; NOT our case since the
  services are masked — but re-verify).
- systemd #40078: v258 double-suspend regression (logind re-triggers).
  Our systemd is 260.5 — check whether the regression applies.
- NixOS #336723: suspend/resume loop with hardware.nvidia.powerManagement.
- CachyOS thread "[GNOME + NVIDIA] System re-suspends automatically a few
  seconds after resume (double suspend issue)" — symptom identical; the
  second resume works fine. GNOME Discourse 33496 "Double suspend issue
  fixed" and 31678 "GNOME suspends a few seconds after waking"
  (suggestion there: `HandleLidSwitchDocked=ignore` in logind.conf).

### SEPARATE bug found (do not conflate)
At resume 15:45:37, `systemd-journald`, `systemd-localed`, and `boltd` all
SIGABRT'd (coredumps in coredumpctl). System services crashing at resume —
explains journal gaps. Also Xwayland restarts on every resume (the older
"graphical resets" chain: resume → clock jump → Xwayland restart). These
are resume-stability bugs in their own right.

## 5. Instrumentation that already exists (keep these!)

1. **`slu-flap-watch.service`** (enabled, active): 2 s ticker (uptime, lid
   state, IRQ counters 78/93/137/181/303) + `dmesg -w` stream +
   dbus-monitor trap on Suspend calls → `/var/log/slu-flap.log`, synced
   every line. Survives hard resets. Enable flag:
   `hardware.surface-laptop-ultra.enableFlapDebug = true` (dotfiles).
   Script is inline in the unit (nixos-on-arm
   `modules/surface-laptop-ultra/default.nix`, `slu-flap-watch` service).
2. **Kernel debug prints (0020 v4)**: `mtk-eint-debug:` lines in the kernel
   log — apply_wake_disable clears, do_suspend wake_mask dumps,
   irq_set_wake calls incl. VETOED. Grep `mtk-eint-debug` in
   /var/log/slu-flap.log.
3. **pm_debug_messages** is on the cmdline → kernel logs
   `PM: Triggering wakeup from IRQ N` at every wake. That is how all wake
   attribution was done.

## 6. Ranked next steps

1. **Resolve the SuspendWithFlags caller to a PID/process.** Fix the
   watcher: in the `slu-flap-watch` script (nixos-on-arm module), replace
   the `busctl status "$sender"` resolution with an absolute path, e.g.
   `info=$(/run/current-system/sw/bin/busctl status "$sender" 2>/dev/null | grep -E "^(PID|Name|Unit)=" | tr '\n' ' ')`.
   Rebuild (`nixos-rebuild switch`, no reboot needed — service-only),
   reproduce one flap cycle, read `/var/log/slu-flap.log`.
2. **Enable mutter/gnome-shell debug for one cycle.** As the user:
   `systemctl --user set-environment G_MESSAGES_DEBUG=all` (new shells
   inherit it; the session shell restarts often enough — or log out/in).
   Reproduce; the journal should name the power plugin's suspend reason
   ("lid is closed", "system idle", "power button", battery critical...).
   Disable afterwards: `systemctl --user unset-environment G_MESSAGES_DEBUG`.
3. **Brute-force test: does it stop when GNOME's suspenders are all
   disabled?** Set logind `HandleLidSwitch=ignore` + user
   `gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type 'nothing'` —
   if the re-suspend persists, the caller is mutter's own path; if it
   stops, it is settings-driven after all.
4. **Check systemd 260.5 for the #40078/#39259 double-suspend logic**
   (logind "suspend on resume if still suspended-for reasons" path) — read
   the issues, check our logind version behavior.
5. If mutter is confirmed and it is the stale-LID variant: the fresh
   GDM-greeter mutter hypothesis matters — the flap continued while the
   USER session was logged in, but greeter sessions also spawn mutter.
   Check `journalctl -b -1 | grep gnome-login` correlation with the DBUS
   call times.
6. Only after the loop is fixed: strip 0020 debug prints (remove the
   `mtk-eint-debug` pr_info blocks from the patch, keep the veto), remove
   `enableFlapDebug`, remove the dbus-monitor block. Commit + push.

## 7. Gotchas / environment notes (READ BEFORE WORKING)

- **Every shell command the operator pastes must be a single line** (no
  backslash continuations) — Kyle's communication preference.
- **Kernel rebuilds**: ccache is wired (`hardware.surface-laptop-ultra.enableSccache`,
  cache at /var/cache/ccache). Full kernel build ~9 min warm-cache ~4-5;
  pinctrl-only patch change ~1-2 min. The RUNNING nix daemon only knows the
  sandbox path after a switch — until then, pass
  `--option extra-sandbox-paths "/run/secrets/sensitive_not_secret_age_key /var/cache/ccache"`.
- **Patching workflow**: patch files live in
  `nixos-on-arm/packages/surface-ultra/kernel-patches/`; a patch is only
  applied if registered in `slu-patches.nix`'s `allPatches` (0020's entry
  exists; forgetting it produced one lost day). Generate patches by
  editing `/tmp/slu-0020-base` (vanilla 7.3.8 + all 001x, git repo) and
  `git diff`. Verify with `git apply --check` against that tree. The mtk-eint.c
  hunk broke TWICE — after regenerating, also verify the C compiles (a real
  nix kernel build, not just apply-check).
- **Keel write-back**: after meaningful work, update
  `~/development/keel/keel/events/2026.md` (+ project record) and push.
  The events file has had rebase conflicts (append-only, both-sides-keep
  resolution is fine).
- **Journal timestamps**: boots start ~6 h slow (RTC local-vs-UTC, §3.3).
  Correlate with the TICK lines in /var/log/slu-flap.log (`date`-based,
  reliable) rather than journal timestamps when comparing across the NTP
  correction.
- The 20 W idle-drain investigation (HIGH PRIORITY per owner) is parked —
  it needs the suspend loop fixed first so a clean idle measurement is
  possible.
- Background docs: `~/dotfiles/docs/surface-ultra-bringup-backlog.md`
  (running backlog, kept current through this work); keel project records
  under `~/development/keel/keel/projects/`.

## 8. TL;DR for the next session

Kernel wake sources: SOLVED and verified (0020 v4 veto; sleeps are long and
clean). The remaining break is a userspace actor calling
`login1.SuspendWithFlags` ~6-15 s after every resume — mutter's power plugin
by binary evidence, reason unknown. Step 1 is fixing the dbus trap's PID
resolution and/or enabling G_MESSAGES_DEBUG for one flap cycle to name it.
Everything is instrumented and survives hard resets; the flap-watch log is
the source of truth.
