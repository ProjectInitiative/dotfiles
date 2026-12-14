# Surface Laptop Ultra (N1X) — s2idle suspend investigation HANDOFF

**Date**: 2026-12-14
**Status**: Root cause of the userspace re-suspend loop **FOUND and FIXED**
(pending `nixos-rebuild switch` + live suspend-cycle verification).
`n1x-wake-timer` had an unpatched bare `cat $S` in its `systemd-sleep` hook,
making `[ "$(cat $P/fires)" != "$(cat $S)" ]` always true (`"0" != ""`) on
every resume and scheduling `systemctl suspend` 6 s after every wake.
Also updated `ikegam/surface-ultra-misc` to `48f0529`, added NVIDIA `patch0012`
(SMMU `F_TRANSLATION` fix), fixed `slu-flap-watch` `busctl` resolution, and
set `time.hardwareClockInLocalTime = true`.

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

### 3.3 RTC clock artifact — FIXED (pending switch)
Firmware/EC writes the RTC as LOCAL time; Linux read UTC, so every boot
started ~6 h slow until NTP corrected (~2 min in). This produced phantom
"6 h sleeps" in journals and boot-list weirdness. Set
`time.hardwareClockInLocalTime = true` in `systems/aarch64-linux/surface-ultra/default.nix`.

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

### 3.6 Hot sleep (~11–14 W NVMe drain) — FIXED (pending switch + reboot)
Closing the lid for 42 min left the machine hot in `s2idle` because
`nvmeSuspendQuirk` was `null`. Per upstream `omarchy-pkgs` patch `1119`
(`ikegam`), without `NVME_QUIRK_SIMPLE_SUSPEND` on Linux 7.3.6+, the SoC
power manager wakes every 0.5 s and draws 11–14 W asleep instead of <2 W.
Set `nvmeSuspendQuirk = "15b7:5050"` (`Sandisk Optimus GX Pro 8100 4TB`)
in `systems/aarch64-linux/surface-ultra/default.nix` (requires reboot for
the kernel cmdline parameter `nvme.quirks=15b7:5050:simple_suspend`).

## 4. Userspace re-suspend loop — ROOT-CAUSED and FIXED (pending switch)

### Root cause
- `/etc/systemd/system-sleep/n1x-wake-timer` (built by
  `nixos-on-arm/packages/surface-ultra/n1x-wake-timer/default.nix`) only
  patched `cat $P/fires` to coreutils `cat`, leaving `cat $S` bare.
- `systemd-sleep` runs with a minimal `PATH` lacking `coreutils`, so
  `$(cat $S 2>/dev/null)` silently failed and expanded to `""` while
  `cat $P/fires` returned `"0"`. `[ "0" != "" ]` was **always true** on
  every resume regardless of wake source (`303=0` in `/var/log/slu-flap.log`).
- `/var/log/n1x-sleep.log` and `journalctl -b -1` confirmed
  `wake-timer: ... timer wake #0, back to sleep in 6 s` and
  `n1x-wake-timer resuspend open` firing on every single resume.
- `systemctl suspend` dynamically constructs `"Suspend" + "WithFlags"`
  (which is why literal grep only matched `libmutter-18.so`) and opens a
  fresh D-Bus connection per invocation (`:1.1457` → `:1.1478` → ...).
- **Fix applied:** bumped `ikegam/surface-ultra-misc` to `48f0529`
  (2026-12-13, which also waits ≥15 s and for RT1320 amp log quietness)
  and updated `substituteInPlace` in `n1x-wake-timer/default.nix` to patch
  `cat $S`, `sleep`, and `journalctl` as well.

### SEPARATE bug found (do not conflate)
At resume (`boot -3`, 15:45:37 / 16:02:29), `systemd-localed`,
`systemd-journald`, and `boltd` all died with `SIGABRT` due to
`Watchdog timeout (limit 3min)!` (`Failed with result 'watchdog'`) on
resume from >3 min s2idle (`boltd` logged `watchdog: enabled [pulse: 259467564286042s]`).
Also Xwayland restarts on every resume (older "graphical resets" chain:
resume → clock jump → Xwayland restart). Watchdog drop-ins (`WatchdogSec=0`)
or monotonic/clock-jump investigation can follow once the suspend loop is verified gone.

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

1. **Switch & verify one real suspend/resume cycle** with fixed `n1x-wake-timer`
   and `slu-flap-watch`: confirm `/var/log/n1x-sleep.log` no longer logs
   `timer wake #0` on lid/button wakes and the machine stays awake cleanly.
2. **Investigate resume `Watchdog timeout` SIGABRTs** (`systemd-journald`,
   `systemd-localed`, `boltd` after >3 min s2idle).
3. **Resume the 20 W idle-drain investigation** once suspend is verified stable.
4. Once both are verified: strip 0020 debug prints (remove `mtk-eint-debug`
   `pr_info` blocks from the patch, keep the veto), disable `enableFlapDebug`,
   and commit + push.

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
