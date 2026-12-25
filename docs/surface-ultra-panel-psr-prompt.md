# Handoff Prompt — Surface Laptop Ultra eDP Panel Power / PSR (`nvidia-open` vs Windows `nvlddmkm`)

## Goal
Find and implement whatever display/eDP power-saving knobs exist on Linux for the **Microsoft Surface Laptop Ultra (N1X / GB20B `10de:2e03`, `3270×2180` 120 Hz mini-LED eDP panel)** to close the **`~5.4–6.7 W` awake panel idle cost** between Linux `DPMS On` and `DPMS Off`.

## Verified Baseline & Evidence (2026-12-22)
- **`DPMS Off` test (`PowerSaveMode=1`, `Discharging`, `bri=25`):**
  - `dpms=On`: **`15.25 W`** (`10 s dE = 40 mWh = 14.4 W`, `gpu = 0.81 W`)
  - `dpms=Off`: **`12.64 → 8.51 W`** (still falling after 20 s; `gpu = 0.81 W` in both states!)
  - The **`3270×2180` panel + eDP link + display engine** burns **`~5.4–6.7 W`** even at `bri=1–25`.
- **Backlight sweep (pre-ASPM/USB4, `Discharging`):**
  - `1/100` = `16.6 W` (`gpu 0.83 W`), `50/100` = `19.3 W` (`+2.7 W`), `100/100` = `24.7 W` (`+8.1 W`).
  - VRR vs fixed `60 Hz`: no notable difference.
- **`n1x-edp-backlight` log clue:**
  - `panel not in luminance-control mode (DPCD 0x721=0x4); not supported, idling`
- **Quick grep of `nvidia-open` `620.85.02` (`kernel-open/` + `src/nvidia/inc/kernel/gpu/disp/`):**
  - Found no obvious `PSR` / `SELF_REFRESH` / `EnablePsr` regkeys in the open display headers or `kernel-open/`.
- **Already tuned & verified (do NOT redo):**
  - `s2idle`: `0.76–0.77 W` raw (`0047` `PSSR` + `0039`–`0045` + `wakeTimerPeriod = 28800`)
  - Awake idle (`bri=25`): **`~14.0 W`** (`0048` `PSLI+PSHI` mirror + `ASPM powersupersave` + `NVDA8100:0[0-2]` `auto`/`suspended` + `TEO` + `HZ_100` + `n1x-epp-profile` freq caps + `PPD` `After=` fix)
  - Ruled out: GPU (`0.8 W`), NVMe (`PS3 0.05 W`), Wi-Fi/BT (`rfkill`), RT1320 amps (`0.0 W`), camera island (`0006` `ccu_power`, `< 0.2 W`).

## Key Paths & Tooling
- **Linux `nvidia-open` (`620.85.02`) package & patches:**
  - `~/development/nixos-on-arm/packages/surface-ultra/nvidia-n1x.nix`
  - `~/development/nixos-on-arm/packages/surface-ultra/kernel-patches/` (examples of open RM patches: `0013`, `0014`)
  - Unpacked source (when in store): `/nix/store/*-source/kernel-open/nvidia-modeset` and `src/nvidia/`
  - Note: `src/nvidia/` (RM) and `kernel-open/` are compiled from source; `nv-modeset-kernel.o_binary` and GSP firmware are closed binaries.
- **Display/backlight helper:** `n1x-edp-backlight` in `~/development/nixos-on-arm/`
- **Windows RE artifacts & tooling:**
  - `/tmp/slu-gpu-ws/` (notes, extracted Windows driver info, `re/Decomp.java`, `re/ghidraproj`)
  - Installed `rea` MCP tools / Ghidra 12.1.4 (and `nvlddmkm.sys` `621.24` / `nv_surface_woa.inf` if extracted on disk or Windows partition).
- **Running findings log:** `~/dotfiles/docs/surface-ultra-gpu-rail-findings.md` (`§26` is latest).

## Tasks
1. **Audit `nvidia-open` (`620.85.02`) full `src/nvidia/` tree & `nvkms` interface:**
   - Search `src/nvidia/src/kernel/gpu/disp/`, `src/nvidia/arch/nvalloc/`, and `kernel-open/nvidia-modeset/` for eDP, DPCD (`0x70`, `0x170`, `0x720`, `0x721`), PSR/PSR2, Adaptive-Sync/ALPM, dynamic link rate/lane scaling, display power gating, backlight luminance control, and any `NVreg_*` / RM regkeys (`nv_surface_woa.inf` equivalents).
   - Check `n1x-edp-backlight` and `nvidia-modeset` DP-AUX access to see what DPCD registers (`0x70`, `0x71`, `0x170`, `0x720`–`0x724`, `0x2000+`) the panel actually advertises.
2. **Reverse-engineer Windows display power policy (`nvlddmkm.sys` / `nv_surface_woa.inf`):**
   - Look for Surface-specific INF regkeys and `nvlddmkm.sys` paths for:
     - eDP **PSR / PSR2 / Panel Replay**
     - **ALPM** (Advanced Link Power Management) / link sleep
     - **DPCD `0x721` luminance-control mode** / mini-LED local dimming / HDR-off SDR optimization
     - **Display engine power gating / clock gating** (e.g. `DISP_HW` / `HFRP_DISP` on MT8901/GB20B).
   - Cross-check every discovered regkey or RM knob against `nvidia-open` `620.85.02`.
3. **Implement what is reachable in open code:**
   - Separate findings into: (a) open RM / `kernel-open` / `n1x-edp-backlight` / DP-AUX knobs we can implement or enable immediately, (b) regkeys accepted by `nv-modeset-kernel.o_binary` / GSP via `NVreg_RegistryDwords`, and (c) capabilities truly missing from closed `620.85.02` firmware/binary.
   - Prototype the lowest-risk open change(s) first; keep changes isolated and reversible.
4. **Measure & document:**
   - Always verify `cat /sys/class/power_supply/BAT1/status` is `Discharging` before trusting `power_now`.
   - Use **reverse-order 10 s `energy_now` deltas** after a settle delay (the EC battery gauge smooths slowly after AC unplug or heavy load changes).
   - Compare `dpms=On` (`bri=25`) vs `dpms=Off`, and record GPU draw (`nvidia-smi --query-gpu=pstate,power.draw --format=csv,noheader`) alongside.
   - Log all findings in `~/dotfiles/docs/surface-ultra-gpu-rail-findings.md` (`§27`).

## Safety / Repo Constraints
- Read-only analysis first; do **not** blind-write undocumented MMIO or DPCD registers without confirming meaning and keeping a clean restore path.
- Do **not** touch unrelated dirty files in `~/dotfiles` (e.g. `modules/home/suites/ai/default.nix`, `modules/home/suites/terminal-env/default.nix`, `packages/tern/default.nix`).
- Do **not** use `pwrap_dev_probe` sysfs on unpopulated DPMT devices (wedges `SSPM_CI` until reboot).
