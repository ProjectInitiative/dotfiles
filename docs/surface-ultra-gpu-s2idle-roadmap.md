# Surface Laptop Ultra (`N1X` / `GB10Y` / `0x2e03`) — Sub-1W `s2idle` GPU Rail-Gating Roadmap

> **Status (2026-12-18):** investigation of both options is done — see
> `docs/surface-ultra-gpu-rail-findings.md` for the results and
> `docs/surface-ultra-windows-gpu-rail-extract.md` for the remaining Windows captures.
> Key corrections to the plan below: `nv_pci_tegra_pm_init()` in `nvidia-open` is **not**
> stubbed (the closed tree is); the blockers are `supports_tegra_igpu_rg` never being set
> and the absence of a power domain to attach to (the ACPI `PFRR` `_ON`/`_OFF` are empty).
> The GPU rail is an **MTK SCPSYS domain** driven by `nvpep.sys` over the SSPM/SCMI
> mailbox (`NVDA8400`, `0x1C8B0000`). (`n1x_carveout_memmap` is the nixos-on-arm `n1x-carveout`
> kernel module, not an nvdriver symbol.) Windows reference binaries (`nvlddmkm.sys` 616.00 ARM64 for `10de:2e03`,
> `nvpep.sys`) were obtained from public downloads — no reboot needed.

**Goal:** Eliminate the remaining `~0.94 W`–`1.12 W` standby gap vs Windows (`1.48 W` Linux `Standby-DRIPS` vs `0.356 W` Windows `sleepstudy`) so `s2idle` drops below `1 W` (cold backpack sleep).

## Established Baseline & Evidence

- **Windows (`docs/surface-ultra-s2idle-windows-check.md`):** `0.356 W` (`140 mWh / 1416.26 s`, `97.2%` HW DRIPS).
- **Linux (`nixos-on-arm` `e448ee2`, Gen 92):**
  - `s2idle` baseline: `1.48 W`–`1.60 W` (`1900 mWh / 4634 s` and `660 mWh / 1485 s`).
  - Ruled out: NVMe (`0034` `CC.EN=0`), Wi-Fi/BT (`mt7925e`/`btusb`), USB root hubs (`usb1..usb8` auto-suspended), `pci-mtk-pwrap` D3, duplicate `n1x_sapd_lps0`.
- **NVIDIA GPU state (`000f:01:00.0`, `0x10de:0x2e03`, `nvidia-open 620.85.02`):**
  - `nvidia-smi --query-gpu=pstate,power.draw`: `P8, 0.94 W` (`1.48 W - 0.94 W = 0.54 W`).
  - `/sys/bus/pci/devices/000f:01:00.0/power/runtime_status`: `active D0`.
  - `/proc/driver/nvidia/gpus/*/power`:
    - `Runtime D3 status: Disabled by default`
    - `Tegra iGPU Rail-Gating: Disabled`
    - `Video Memory Self Refresh: Not Supported` / `Video Memory Off: Not Supported`
    - `S0ix Power Management: Platform Support: Supported / Status: Disabled`
- **Confirmed root cause in `nvidia-open 620.85.02` (`nv-kernel.o_binary` + `nvidia/`):**
  - `_nv000682rm` (`nv-kernel.o_binary` `.text+0xcfbee0`): `S0ix` (`[x23, #577]`) is gated on `GC6`/`GCOff` (`[x20, #2916]`), which `GB20B`/`GB10Y` reports as unsupported.
  - `rm_init_dynamic_power_management` (`nv-kernel.o_binary` `.text+0xcfadc0`):
    - Checks `nv_dynamic_power_available(nv)` (`nv->sysfs_config_file != NULL`) and `(pr3_acpi_method_present | nv->supports_tegra_igpu_rg)` (`[x19, #689]`).
    - When `DynamicPowerManagement == 3`, checks `nv->supports_tegra_igpu_rg`, calls `nv_pci_tegra_pm_init(nv)`, and on `NV_TRUE` sets `nv->is_tegra_pci_igpu_rg_enabled = 1` (`[x19, #690]`) and calls `nv_allow_runtime_suspend(nv)`.
  - **`nvidia/nv.c:5962-5968`:** `nv_pci_tegra_pm_init(nv_state_t *nv)` is stubbed out to `return NV_FALSE;`.
  - `nvidia/nv-clk.c:511-517` already guards `GB10Y` clock programming on `nv->is_tegra_pci_igpu_rg_enabled && !pm_runtime_active(nvl->dev)`.

---

## Option 1: Implement `GB10Y` (`0x2e03`) Rail-Gating in `nvidia-open 620.85.02` (Recommended First)

This keeps the working Wayland/Vulkan/CUDA/GSP-RM stack and targets only the missing platform power-gating hook.

### Phase 1 — Inspect ACPI / PEP / Windows `nvlddmkm.sys`
1. **Locate Windows driver artifacts** (from Windows partition `p1`/`p3` or existing dumps):
   - Extract `nvlddmkm.sys`, `n1x` PEP/power-wrap `.sys` drivers, and ACPI DSDT/SSDT tables for `000f:01:00.0` (`NVDA...` / `PCIe` RP `PNP0A08:0f` / `SSPM_CI NVDA8400:00`).
2. **Trace ACPI & power-domain bindings on Linux:**
   - Inspect `/sys/bus/pci/devices/000f:00:00.0/firmware_node` and `000f:01:00.0/firmware_node` (`_PR0`/`_PR3`/`_PS0`/`_PS3`/`_DSM`).
   - Check if `SSPM_CI` (`NVDA8400:00`, IRQs `39`/`40`) or `n1x_power_wrap` exposes clock/power-domain/reset calls for the GPU island (`GB10Y`), similar to `surface-ccu-boot` (`NVDA8600:00`).
3. **Reverse-engineer `nvlddmkm.sys` (Ghidra/REA):**
   - Find the D0->D3 / Modern Standby (`IRP_MN_SET_POWER` / PoFx `ComponentIdleStateCallback` / `PepDpm`) path for `10de:2e03`.
   - Identify:
     - GSP-RM / GPU quiesce RPC or state-save sequence before rail power-off.
     - Exact ACPI `_DSM` / `SSPM_CI` mailbox / MMIO register sequence used to cut and restore the `GB10Y` GPU power rail.

### Phase 2 — Wire `nvidia-open` C Glue + RM Flags
1. **Enable `nv->supports_tegra_igpu_rg` (`[nv + 689]`):**
   - Check where RM sets `supports_tegra_igpu_rg` in `nv-kernel.o_binary` (`.text` xrefs writing `[x*, #689]`), or whether `nv_state_t` can be initialized/overridden in `nvidia/nv-pm.c` / `nvidia/nv.c` for `0x2e03`.
2. **Implement `nv_pci_tegra_pm_init()` and `nv_pci_tegra_pm_deinit()` (`nvidia/nv.c:5962-5975`):**
   - Wire `pm_runtime` callbacks / power-domain / `SSPM_CI` / ACPI power-resource calls matching Windows `nvlddmkm.sys`.
   - Verify `/proc/driver/nvidia/gpus/*/power` flips to `Tegra iGPU Rail-Gating: Enabled` and `Runtime D3 status: Enabled`.
3. **Verify `s2idle` & `runtime_status`:**
   - Confirm `000f:01:00.0/power/runtime_status` transitions to `suspended` (`D3cold`/`D3hot`) when idle and during `s2idle`.
   - Measure with `sudo ~/slu-sleep-watts.sh` (target: **`< 0.6 W`**).
   - Verify clean resume (display, Wayland compositor, `nvidia-smi`, CUDA/Vulkan) across multiple suspend/resume cycles.

---

## Option 2: Bring Up `GB20B` (`0x2e03`) in `nvdriver` (`~/development/nvdriver`)

Clean-room Rust driver (`nvidia_rs.ko`). Currently `docs/50-series-notes.md:18` marks `GB10 / GB20B (10de:2e12)` as **"offline wiring only"** and `EnableS0ixPowerManagement` is hardcoded `0` (`kernel-open/nvidia/procfs_params.h:78`).

### Phase 1 — Add `0x2e03` (`N1X` / `surface-ultra`) Hardware Profile
1. Add `10de:2e03` alongside `10de:2e12` in `nvdriver`'s `GB20B` product/device tables (`abi/hardware/product-matrix.json`, PCI ID tables, `PMC_BOOT_0` detection).
2. Capture `nv-kernel.o_binary` / `GSP` firmware layout for `gb10y` (`620.85.02` vs `580` in `nvdriver`).

### Phase 2 — Live `GB20B` GSP-RM + `nv_carveout_memmap` Bring-Up
1. Reconcile `nvdriver`'s BAR1/VRAM path with `N1X` unified carveout memory (`n1x_carveout_memmap`).
2. Boot `GSP-RM` on `0x2e03` (`bringup=1` -> `nvidia-smi` / CUDA smoke test).

### Phase 3 — NvDisplay (`0xcb70`) + Wayland/DRM + Rail-Gating
1. Wire `nvdriver`'s `NvDisplay` (`0xcb70`) + `nvidia-drm` DMA-BUF/PRIME/GEM ABI on `aarch64` so GNOME Shell (`Mutter`) runs cleanly.
2. Implement `pm_suspend` / `pm_resume` + `GB10Y` rail-gating (using the same `SSPM_CI`/ACPI sequence from Option 1 Phase 1) and enable `S0ix` in `rmapi_node.c`.
