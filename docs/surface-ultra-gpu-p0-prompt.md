# Investigation Prompt: Surface Laptop Ultra GPU stuck at `P0 @ 2340 MHz` (6.2 W idle)

## Goal
Find out **why** the NVIDIA GB20B iGPU (`000f:01:00.0`, `10de:2e03`) stays pinned at **`P0 @ 2340 MHz` (~6.2–7.6 W)** at desktop idle (`2%` util, `dec=0%`) instead of ramping down to `P4`/`P8` (~1–2 W), and propose the smallest safe fix.

*(Secondary, quick side-check: note why `loft` and `tailscaled` were burning `32.9%` and `28.0%` CPU in a 2 s `top` sample.)*

## Hardware / System State
- **Host:** Microsoft Surface Laptop Ultra (NVIDIA N1X / MT8901 / GB20B `10de:2e03`, `aarch64-linux`)
- **Kernel:** Linux `7.3.8` + `nvidia-open 620.85.02` (`nixos-on-arm` head `2a4e3cc`)
- **Current snapshot (2026-12-21, AC charging):**
  ```text
  GPU: 6.20 W, 2% util, dec=0%, P0 @ 2340 MHz, 52.4°C
  CPU: 87.7% idle, avg_freq=1.35 GHz (balanced / schedutil)
  ```
- **During YouTube playback (with `nvidia-vaapi-driver 0.0.17`):**
  ```text
  LIBVA_DRIVER_NAME=nvidia  NVD_BACKEND=direct  MOZ_DISABLE_RDD_SANDBOX=1
  GPU: 7.57 W, 6% util, dec=2-3%, P0 @ 2340 MHz
  Firefox RDD Process: 129-179% CPU
  ```
- **Earlier baseline (before `nvidia-vaapi-driver`):**
  ```text
  GPU: 2.75 W, 20% util, P4 @ 1365 MHz, 49.9°C
  ```
  Notice the GPU **was** in `P4 @ 1365 MHz` (`2.75 W`) before `nvidia-vaapi-driver` / `NVD_BACKEND=direct` was enabled (or before Firefox opened an NVDEC context).

## Key Files
- Host config: [systems/aarch64-linux/surface-ultra/default.nix](file:///home/kylepzak/dotfiles/systems/aarch64-linux/surface-ultra/default.nix)
- Firefox config: [modules/home/browsers/firefox/default.nix](file:///home/kylepzak/dotfiles/modules/home/browsers/firefox/default.nix)
- SLU NixOS module: [modules/surface-laptop-ultra/default.nix](file:///home/kylepzak/development/nixos-on-arm/modules/surface-laptop-ultra/default.nix)
- Running findings log: [docs/surface-ultra-gpu-rail-findings.md](file:///home/kylepzak/dotfiles/docs/surface-ultra-gpu-rail-findings.md)
- Power Wrap / NVIDIA patches: `~/development/nixos-on-arm/packages/surface-ultra/`

## Specific Questions to Answer
1. **Does `P0 @ 2340 MHz` drop back to `P4`/`P8` when Firefox is closed** (i.e. is `nvidia-vaapi-driver` / `NVD_BACKEND=direct` / Firefox holding an NVDEC or CUDA/GL context that forces `P0`)?
2. **Check `nvidia-smi -q -d PERFORMANCE,POWER,CLOCK`** (clocks throttle reasons, power limit, persistence mode, `Pstate` floor) and **`/proc/driver/nvidia/gpus/000f:01:00.0/power`**.
3. **Check `nvidia-smi` process list** — which processes hold GPU contexts and whether `nvidia-open` supports lower clocks (`P8`) on GB20B / `620.85.02`, or if `NVreg_EnableTegraIgpuRailGating=1` / `power_wrap` `BestPerf = 4` (`0x1C871E00`) / `nvidia-powerd` affects it.
4. **Compare `NVD_BACKEND=direct` vs `NVD_BACKEND=egl`** (or `nvidia-vaapi-driver` settings) for both `RDD Process` CPU and GPU `Pstate`.
5. **Quickly check `journalctl -u loft -n 30` and `journalctl -u tailscaled -n 30`** to see why both spun at ~30% CPU.

## Constraints
- Do **not** modify `nixos-on-arm` or rebuild without confirming with the user first.
- Do **not** probe unpopulated `DPMT` devices via `pwrap_dev_probe` sysfs (wedges `SSPM_CI` mailbox until reboot).
- Battery measurements are only meaningful when `BAT1/status == Discharging`.

## Deliverable
A concise report listing:
- Exact root cause of the GPU staying in `P0 @ 2340 MHz` (and whether `NVD_BACKEND=direct` triggered it).
- Exact reason `loft` and `tailscaled` were busy.
- The smallest safe fix to get the GPU back down to `P4`/`P8` at idle and cut YouTube playback power.
