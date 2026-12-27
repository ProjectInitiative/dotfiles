# Surface Laptop Ultra — GPU Rail-Gating Investigation Findings (2026-12-18)

Follow-up to `docs/surface-ultra-gpu-s2idle-roadmap.md` (Options 1 and 2).
All work was read-only w.r.t. the running system; scratch workspace was `/tmp/slu-gpu-ws`
(not committed). Companion runbook for the remaining Windows captures:
`docs/surface-ultra-windows-gpu-rail-extract.md`.

## 1. Executive summary

The roadmap's premise was slightly off in a way that **helps**: the `nvidia-open` C code
for Tegra iGPU rail-gating is **not** stubbed out — it is fully present and compiled into
the running module. Two small things stop it from engaging, and one genuinely new piece
(a ~200-line rail driver) is needed to actually cut the rail.

| | Option 1 (`nvidia-open` 620.85.02) | Option 2 (`nvdriver`, Rust) |
|---|---|---|
| Status | **Path of least resistance** — 2 small C patches + 1 new small driver | Phase 1 (device profile) is ~50-90 lines; Phase 2+ is a large bring-up |
| Blockers | (a) `supports_tegra_igpu_rg` never set; (b) no power domain to attach to | GSP-RM bring-up on `0x2e03` never attempted; `n1x_carveout_memmap` lives in nixos-on-arm, not nvdriver |
| Unknowns | SSPM/SCMI command words + doorbell offset (runtime) | real `PMC_BOOT_0` for `2e03` |

**Is the goal (sub-1 W `s2idle`) achievable?** Yes, and the evidence is strong:
Windows reaches 0.356 W on this exact hardware, and its sleepstudy shows
`\_SB.PCIF.RP0/IGPU` gated 99.9% of the time (0.11 s active). The GPU's ~0.94 W idle draw
is the bulk of the 1.12 W Linux gap. The mechanism Windows uses is now identified
(NVIDIA PEP driver → SCMI mailbox on the MTK SSPM device, gating MTK SCPSYS power domains).
What remains is implementation, not discovery — with one caveat: the last two constants
(SCMI command IDs, doorbell offset) live in runtime data and need either a Windows register
dump or a longer RE session.

## 2. Option 1 — what is actually missing

### 2.1 The C implementation is complete and compiled in

Built `nvidia.ko` (nix store `1sm6a3vy…-nvidia-open-620.85.02-7.3.8`) imports
`dev_pm_domain_attach`, `dev_pm_genpd_suspend`, `dev_pm_genpd_resume`,
`pm_runtime_forbid`, `pm_runtime_enable`, `of_property_read_u32`. Kernel config has
`CONFIG_PM_DEVFREQ=y`, `CONFIG_PM_GENERIC_DOMAINS=y`, `CONFIG_PM_GENERIC_DOMAINS_OF=y`.

Call chain in `kernel-open/`:

| step | site |
|---|---|
| probe → RM init | `nvidia/nv-pci.c:1217` `rm_init_private_state()` (RM sets `is_tegra_pci_igpu`) |
| dynamic PM init | `nvidia/nv-pci.c:1383` `rm_init_tegra_dynamic_power_management()` |
| RM gate | blob `.text+0xcfadc0`: requires `(pr3_acpi_method_present \| supports_tegra_igpu_rg)`; with `DynamicPowerManagement==3` requires `supports_tegra_igpu_rg` |
| pm init | `nvidia/nv.c:6225 nv_pci_tegra_pm_init()` — **real implementation** (the closed tree `kernel/nvidia/nv.c:5962` is the stub) |
| power-domain attach | `nvidia/nv.c:6189 nv_pci_tegra_register_power_domain()` — needs `of_node` + DT `power-domains` |
| success | `is_tegra_pci_igpu_rg_enabled = 1`; `/proc/driver/nvidia/gpus/*/power` flips to `Enabled` |
| suspend / resume | `nvidia/nv.c:4818` `dev_pm_genpd_suspend()`, `:4926` `dev_pm_genpd_resume()` |
| clock guard | `nvidia/nv-clk.c:511-517` |

### 2.2 Blocker A — `supports_tegra_igpu_rg` is never set in open C

Grep: only `common/inc/nv.h:498` (declaration), `nvidia/nv-pci.c:878` (read) and the RM blob.
The RM sets it from the GC6/GCOff capability report, which GB10Y reports as unsupported
(`/proc/driver/nvidia/gpus/*/power`: `Video Memory Self Refresh: Not Supported`,
`Video Memory Off: Not Supported`).

Fix: force it for `0x2e03` right after `rm_init_private_state()` (`nv-pci.c:1217`), i.e.
before `rm_init_tegra_dynamic_power_management()` at `nv-pci.c:1383` (the RM consults the
flag inside that call). Hazard: `nv_init_tegra_gpu_pg_mask()` (`nv-pci.c:870`) does
`of_property_read_u32(pci_dev->dev.of_node, …)` → NULL deref on an ACPI platform; needs an
`if (np)` guard.

### 2.3 Blocker B — no power domain to attach to, and no ACPI rail

- `\_SB.PCIF.RP0.IGPU` (the GPU ACPI node, `SSDT3.dsl:2159`) has no `_PR0/_PR3` of its own.
  Its parent `\_SB.PCIF.RP0` (`SSDT3.dsl:2143`) points `_PR0/_PR3/_PRR` at
  `PowerResource (PFRR)` — whose **`_ON` and `_OFF` are empty** (`SSDT3.dsl:282`).
  So ACPI has nothing to gate; `dev_pm_domain_attach()` would find at best a no-op domain.
- `\_SB.PEPD` (`NVDA6210` / `PNP0D80`, `DSDT.dsl:6801`) is the Windows PEP device. Its `_DSM`
  has 4 UUIDs; the Microsoft Modern Standby one (`11e00d56-…`) functions 3..9 are pure
  `Notify(PEPD, 0xC3..0xC9)` shims — the work is in the PEP driver.
- `\_SB.SSPM` (`NVDA8400`, `DSDT.dsl:15745`) is the SoC power/mailbox device:
  `Memory32Fixed(0x1C8B0000, 0x20000)` + GSIs `0x3B4/0x3B6` (Linux IRQ 39/40), no methods.
- Linux has **no driver** for either `NVDA6210` or `NVDA8400`.

### 2.4 The PEPD `_DSM` payloads decode to the MTK SCPSYS domain tables

Evaluated offline with ACPICA `acpiexec` (they are static AML packages):

| UUID `596ff91f-…` func | content |
|---|---|
| 1 | `"Tumaz"` (MT8901 codename), `0x01AD`, `0x07`, MMIO list: `0x1C800000`, `0x1C87B000`, `0x1C87B004`, `0x26`, `0xA9`, `0x0F`, `0x3C`, `0x09`, `0x1C874004`, `0x1C874040`, `0x1C87B008` |
| 2 | 7 hardware rails: `HW01-02.DDREN` 0x50/0x40/0x4F, `HW03.APSRC` 0x90/0x38/0x09, `HW04.EMI` 0xC8/0x39/0x0A, `HW05.BUSPLL` 0x0174/0x39/0x0B, `HW06.INFRA` 0x0101/0x3B/0x0C, `HW07.SRCCLKENA/26M` 0x15/0x3A/0x0D, `HW08.VCORE` 0x013C/0x38/0x0F |
| 3 | SCPSYS domain list #1 (0x81 entries): `HFRP_DISP`=2, `HFRP_DLA`=3, `HFRP_HDA`=4, **`HFRP_IGPU`=5**, `SSPM`=0x10, `SCPSYS`=0x11, `IGPU`=0x15, `MM_PROC`=0x0D, … |
| 4 | SCPSYS domain list #2 (0x73 entries): `IGPU`=10, `SCPSYS`=6, `SSPM`=5, `IMGSYS`=1, `CAMSYS`=2, … |
| 5 | `0x1000`, `0x1004`, `0x1008` |

UUID `516bb664-…` f1 = the DPMT device list (78 entries), including
`\_SB.PCIF.RP0.IGPU`, `\_SB.PCIF.RP0`, all 6 CPU clusters, USB/UBF/I2C/SPI/DLA/DSP/ISP.

`GDSC(device-path)` fills the `SRTP` standby-constraint package but has branches only for
USB/UBF/PCI/RP0/DSP/I2C — not for the IGPU (it takes the default path).

⇒ **The GPU rail is an MTK SCPSYS power domain** (`HFRP_IGPU` / `IGPU`), driven on Windows by
`nvpep.sys` over the SSPM/SCMI mailbox. Linux mainline `mtk-pm-domains` does not know
MT8901/"Tumaz", and this box boots ACPI (no DT node), so the rail driver must be an
ACPI-bound driver / genpd provider.

### 2.5 What `nvpep.sys` does (static RE + headless Ghidra)

`nvpep.sys` (NVIDIA PEP, ARM64, 0.48 MB, sha256 `94422848…a4ccd500`) links NVIDIA's DMF
modules **DMF_Mailbox** + **DMF_Scmi** — SCMI over shared memory:

- doorbell/status = 32-bit MMIO pointer at mailbox ctx `+0x10`, written with `1<<channel`
  (`FUN_1400481c8`), read at `FUN_1400482d8`;
- shared-memory base at ctx `+0x30`, per-channel stride at PEP ctx `+0x48` — confirmed by
  decompiling `FUN_1400485b8`: `slot = shmem_base + stride * channel`;
- 0x38-byte SCMI message, 6 command words at `+0x20..+0x37` (`FUN_1400470c0`);
  3 response words; ISR frees the slot (`FUN_1400479c8` → `FUN_140048fd8`);
- `PoFxRegisterPlugin` callbacks at `0x14000cf50 / 0x14000cf60 / 0x14000d0a0`;
- 10 ACPI method handlers matching PEPD's methods (`PLID, PSHI, PSLI, PSSR, GWPD/GWPS, GSFA,
  GSIN, CKSR, GDSC, ELST`) via the `AeiB/AeiC/AeiI/AeiS` target paths, plus `_DSM` helper
  `ATMo.AeiC._DSM` at `0x140074bc8`;
- per-device 0xa8-byte table (ptr `[PEP+0x238]`, count `[PEP+0x234]`), populated from a TLV
  buffer by `FUN_140004da8` (tag dispatch: `140003ef8`/`1400040c8`/`140004928`/`140004298`);
- registry knobs: `SSPMCMFLOW`, `SspmCmdTimeout`, `SspmBusyCmdTimeout`, `SkipScmiFlag`,
  `SleepstudyFlags`, `DisablePCIeWakeSource`, `StandbyConstraintSettings`, `DVFSRC`,
  `CpuIdle\SuspendMode`, `Wps*`/`EffRank`/`PerfRank`, `HibernateSettings`.

**Still unresolved (runtime data, not static):** the numeric SCMI command words for the GPU
rail transition (no static immediates) and the doorbell register offset inside `0x1C8B0000`
(set through DMF vtable indirection).

## 3. Option 2 — `nvdriver` GB20B/GB10Y (10de:2e03)

- `2e03` appears nowhere in nvdriver. Add it via the hand-maintained `CMP_UNLOCK_PRODUCTS`
  slice (`src/nvidia/src/hardware.rs:42-165`) — avoids churning the 580.178.04-pinned
  fixtures (`abi/hardware/product-matrix.json` digest-pinned in `provenance.json`, with
  `PRODUCTS.len()==1129` guards in `hardware.rs:477` and `tools/generate_hardware.py:13-14`).
- Name override needed (`hardware.rs:179`), since the 580 oracle table returns "Unknown".
- HAL/firmware side already knows GB10Y: `GspFirmwareChipFamily::Gb10y = 11`
  (`src/nvidia/src/gpu/gsp_boot.rs:1701`) selected for `(Blackwell1, impl 0xb)`;
  `CHIPS[63]` admits the tuple; `TEGRA_SOC_PROFILES` T264/GB20B has `supports_railgating=true`.
- Inferred identity: GB10Y = Blackwell1 impl 0xb ⇒ `PMC_BOOT_0 = 0x1ab000a1`
  (GB20B is Blackwell2 `0x1bb000a1`) — **unverified on hardware**.
- `n1x_carveout_memmap` (named in the roadmap) is **not an nvdriver symbol**: it is the
  nixos-on-arm kernel module `nixos-on-arm/packages/surface-ultra/n1x-carveout`
  (`softdep nvidia pre: n1x_carveout_memmap`, `modules/surface-laptop-ultra/default.nix`),
  which calls `memremap_pages(MEMORY_DEVICE_PRIVATE)` over the firmware-hidden GPU carveout
  ranges so stock nvidia-open works. In nvdriver the closest code is
  `gpu/gsp_boot.rs:589-616` (`calculate_wpr_carveout_size`) and `:332-343`
  (`init_wpr_meta_gb10b`); in nvidia-open it is `nv-os-carveout-memory.c`.
- `EnableS0ixPowerManagement = 0` confirmed at `kernel-open/nvidia/procfs_params.h:78`.

Phase 1 patch list (~50-90 lines, 2-4 files) is in the scratch notes
(`/tmp/slu-gpu-ws/notes/agent-nvdriver.md`); summary: `hardware.rs` override + name override
+ tests, `chip_arch.rs`/`gsp_boot.rs` test pins, `docs/50-series-notes.md` row.

## 4. Windows reference artifacts (obtained without booting Windows)

| artifact | source | notes |
|---|---|---|
| `SurfaceLaptopUltra_Win11_28000_26.121.12892.0.msi` (1.65 GB) | Microsoft Download Center id=108884 | contains `nvpep.sys`, `nvadsp/nvCCU/nvSCP/nvCmdq/nvsrootmbx/nvgpio/nvPda/nvpcf.sys`, Surface ACPI/platform drivers. **No `nvlddmkm.sys`** |
| `616.00_DeveloperPreview_win11_arm64_International.exe` (739 MB) | developer.download.nvidia.com | contains `Display.Driver/nvlddmkm.sys` (122.8 MB ARM64), `nv_surface_woa.inf`, `gsp_ga10x.bin`, `NVPCF/nvpcf.sys` |

`nv_surface_woa.inf` lists **our exact device**:
`PCI\VEN_10DE&DEV_2E03&SUBSYS_01091414` = "NVIDIA RTX Spark N1X (6144-core Blackwell RTX GPU)"
(plus `2E06`, `2E13`).

For `2e03` the INF sets: `EnableRuntimePowerManagement=1`, `PCIEPowerControl=0x35`,
`R590WOA_5680621/5830762/6194194/6265715=1`, and **deletes** `RMUseAggressiveGC6`.
`nvlddmkm.sys` carries `AllowHWGC6`, `RMGC6Feature/Parameters/Stats`, `RMGCOffFeature`,
`EnableGC6InDisplayOffState`, `GC6Threshold`, `RequestCorePowerRail`, `PWR_RAIL_MISMATCH`,
`UNLOAD_DRIVER_VOLTAGE_RAIL_0..4`, `RMSkipTegraClkInit`, `RMTegraClkConfig`.

## 5. Recommended next steps

1. **Windows capture** (runbook: `docs/surface-ultra-windows-gpu-rail-extract.md`):
   `kdARM64` dumps of the SSPM window `0x1C8B0000` and SCPSYS block `0x1C87B000` in D0 vs D3,
   `nvpep` parameters, installed driver build, GPU PnP power caps.
2. **Option 1 harness patch** (testable immediately, no rail cut yet): force
   `supports_tegra_igpu_rg` for `0x2e03` after `rm_init_private_state()`, guard
   `nv_init_tegra_gpu_pg_mask()`, add a non-DT attach path in
   `nv_pci_tegra_register_power_domain()`. Expected observable:
   `/proc/driver/nvidia/gpus/*/power` → `Tegra iGPU Rail-Gating: Enabled`, and
   `000f:01:00.0/power/runtime_status` reaching `suspended`.
3. **Rail driver** (genpd provider bound to `NVDA8400`, or direct hook replacing
   `dev_pm_genpd_suspend/resume` at `nv.c:4818/4926`) implementing the Windows sequence.
   Validate with `sudo ~/slu-sleep-watts.sh` (target < 0.6 W).
4. **Option 2 Phase 1** patch on a branch in `~/development/nvdriver`, then confirm the real
   `PMC_BOOT_0` on hardware.
5. Optional: add `GHIDRA_INSTALL_DIR = "${pkgs.ghidra}/lib/ghidra";` to the `rea` env block
   in `modules/home/suites/ai/default.nix` so REA's decompiler works (Ghidra 12.0.4 is
   already in the nix store; headless decompilation via
   `ghidra-analyzeHeadless … -postScript Decomp.java <addr>` works today).

## 6. Open questions

1. Actual `PMC_BOOT_0`/`PMC_BOOT_42` for `10de:2e03` (inferred `0x1ab000a1` / `0x1aba1000`).
2. SCMI protocol/message IDs for the GPU rail transition (runtime TLV → 0xa8 table).
3. SSPM doorbell register offset inside `0x1C8B0000`.
4. ~~Source of the roadmap's `n1x_carveout_memmap` name~~ — resolved: it is the nixos-on-arm
   `n1x-carveout` kernel module (see §3).
5. Whether `2e03` allows PCIe FLR like other Blackwell1 (nvdriver currently allows it).
6. Whether the RM sets `is_tegra_pci_igpu` for `2e03` (affects BAR validation skip and the
   `nv-clk.c:511` guard).

## 7. Implementation progress (2026-12-18, second pass)

Done and switched into the running system (`nh os switch`):

- **REA Ghidra provider** — added `GHIDRA_INSTALL_DIR = "${pkgs.ghidra}/lib/ghidra";` to
  the `rea` env block in `modules/home/suites/ai/default.nix`; `nh os switch` regenerated
  `~/.pi/agent/mcp-adapter.json`. The REA MCP server needs a pi restart to pick up the new
  env (the running server still reports `GHIDRA_INSTALL_DIR is not set`).
- **nvidia-open harness patch** — `nixos-on-arm` commit `6afb28d`:
  `packages/surface-ultra/nvidia-patches/0013-n1x-rail-gating-harness.patch`, wired into
  `patchesOpen` in `nvidia-n1x.nix`, with `NVreg_EnableTegraIgpuRailGating=1` in the
  `extraModprobeConfig` (`modules/surface-laptop-ultra/default.nix`). The patched module
  built (`+11.6 KiB`) and is in the new generation — **a reboot is required** for it to load.
  - After reboot check: `cat /proc/driver/nvidia/gpus/*/power` should show
    `Tegra iGPU Rail-Gating: Enabled`; `dmesg | grep -i 'NVRM'` should show
    `forcing supports_tegra_igpu_rg for GB10Y (10de:2e03)` and
    `continuing without a power domain (harness mode)`;
    `/sys/bus/pci/devices/000f:01:00.0/power/runtime_status`.
  - Revert without rebuilding: set `NVreg_EnableTegraIgpuRailGating=0` in the modprobe
    config (or boot the previous generation).
  - The harness does **not** cut the rail (no genpd/SSPM provider) — it only makes
    `is_tegra_pci_igpu_rg_enabled` true so the rest of the path can be exercised.
- **pi activity-summary** — thinking blocks no longer scroll (marquee): the one-line summary
  now anchors on the opening sentence instead of the streaming tail, and the working loader
  shows the opening clause + a word counter.
- **`n1x_carveout_memmap`** — corrected: it is the nixos-on-arm `n1x-carveout` kernel module
  (`softdep nvidia pre: n1x_carveout_memmap`), not an nvdriver symbol.

## 8. Harness boot failure (2026-12-18) — patch 0013 Oopses at module load

**Status: harness FORCED OFF (`NVreg_EnableTegraIgpuRailGating=0`). Do not re-enable
until `nv_pci_tegra_pm_init()` guards a NULL platform device.**

First reboot with the §7 harness (gen 97, Dec 18 10:43, nixos-on-arm `6afb28d`) never
reached a usable system. Two boots were attempted; both died in the `nvidia` module load.
Symptom as seen on the console: module loading appears to fail with a memory error, then
`Failed to mount /boot`. Last known good generation = **96** (Dec 18 10:39, unpatched
`nvidia-open` `v77zv2fa…`); first bad = **97** (`wg59x0s6…` + the modprobe option).

### Evidence (journald, boot `-1` 12:04 and `-2` 12:00; both logs still in the journal)

```
Internal error: Oops: 0000000096000004 [#1]  SMP
CPU: 8 UID: 0 PID: 1588 Comm: nv-probe-000f:0 Tainted: G  O  7.3.8 #1-NixOS PREEMPTLAZY
pc : _raw_spin_lock_irqsave+0x2c/0x90
lr : pm_runtime_enable+0x24/0x110
Call trace:
 nv_pci_tegra_pm_init+0x80/0xd0 [nvidia]
 rm_init_dynamic_power_management+0x230/0x2e0 [nvidia]
 nv_pm_init_dynamic+0x54/0x90 [nvidia]
 nv_pci_probe_body.isra.0+0x9e4/0x1330 [nvidia]
 nv_pci_probe_deferred_worker+0x1c/0x40 [nvidia]
 kthread+0x134/0x150
x0 : 00000000000000ec          <-- NULL-derived pointer
note: nv-probe-000f:0[1588] exited with irqs disabled
note: nv-probe-000f:0[1588] exited with preempt_count 1
```

~90 s later, the collateral damage (this is the "failed to mount /boot"):

```
systemd-modules-load.service: start operation timed out. Terminating.
boot.mount: Failed with result 'timeout'.
Failed to mount /boot.
FAT-fs (nvme0n1p5): IO charset iso8859-1 not found
Dependency failed for Watch /boot/loader/entries for NixOS generation updates.
```

`nls_iso8859-1.ko.xz` is present and listed in `modules.dep` in both gens — the
"IO charset not found" is **not** a missing module. The Oops left CPU 8 wedged with IRQs
disabled, so `request_module("nls_iso8859-1")` never returned and vfat gave up. In the
12:04 boot the machine died ~1 s after the Oops.

### Cause

Patch 0013 forces `nv->supports_tegra_igpu_rg = NV_TRUE` for `10de:2e03`, so
`nv_pci_tegra_pm_init()` actually runs on this ACPI platform. That path ends in
`pm_runtime_enable(&plat_dev->dev)` where `plat_dev` comes from a device-tree node
(`of_find_device_by_node`) — NULL here, so `&plat_dev->dev` = `0xec` and
`_raw_spin_lock_irqsave` faults on it. The patch guards the DT *property* reads
(`nv_pci_tegra_register_power_domain()`, `nv_init_tegra_gpu_pg_mask()`) but not the
platform device used for `pm_runtime_enable()` / `pm_vt_switch_required()`.

### Revert applied / fix still needed

- Applied: `options nvidia NVreg_EnableTegraIgpuRailGating=0` in
  `nixos-on-arm/modules/surface-laptop-ultra/default.nix`. Patch 0013 stays applied (all
  its new branches are gated on that parameter), so no nvidia rebuild is needed.
- Fix for the patch: return `NV_FALSE` from `nv_pci_tegra_pm_init()` when
  `nvl->dev->of_node` (or the looked-up platform device) is NULL, before
  `pm_runtime_enable()`.

## 9. Patch 0013 fix — NULL PCIe controller (2026-12-18, second attempt)

The §8 Oops is `pm_runtime_enable(NULL)` reached from `nv_pci_tegra_pm_init()`:

```c
while (bus->parent) bus = bus->parent;
bridge = to_pci_host_bridge(bus->bridge);
ctrl = bridge->dev.parent;          /* NULL on this platform */
pm_runtime_enable(ctrl);            /* faults in _raw_spin_lock_irqsave() */
```

On this ACPI platform the PCI host bridge device (`pci000f:00`, parent of
`000f:00:00.0`) has **no parent device** (`/sys/devices/pci000f:00/..` →
`/sys/devices`), so `ctrl == NULL` and `dev->power.lock` sits at offset `0xec`
— exactly the fault address in the gen 97-99 Oops. (The earlier note about
`of_find_device_by_node` / a DT platform device was wrong: there is no such
call on this path.)

Fix applied to `0013-n1x-rail-gating-harness.patch` (nixos-on-arm `2fd26af`):

- `nv_pci_tegra_pm_init()`: guard `bus->bridge`/`bridge`/`bridge->dev.parent`;
  call `pm_runtime_enable(ctrl)` only when `ctrl != NULL`, otherwise log
  `NVRM: no PCIe controller device; skipping pm_runtime_enable`. The GPU-side
  autosuspend-delay setup and `return NV_TRUE` are unchanged.
- `nv_pci_tegra_pm_deinit()`: same guard before `pm_runtime_disable(ctrl)`.

`NVreg_EnableTegraIgpuRailGating=1` is back on in
`modules/surface-laptop-ultra/default.nix`; the patched module
(`hp8p1kcr…-nvidia-open-620.85.02-7.3.8`) contains the new strings and is in
the new generation. A reboot is required to load it.

Expected after reboot:
- `dmesg | grep -i NVRM` → `forcing supports_tegra_igpu_rg for GB10Y (10de:2e03)`,
  `no dt node; continuing without a power domain (harness mode)`,
  `no PCIe controller device; skipping pm_runtime_enable`
- `/proc/driver/nvidia/gpus/*/power` → `Tegra iGPU Rail-Gating: Enabled`
- still **no** rail cut (no genpd/SSPM provider); watch for `runtime suspend`
  errors (`rm_transition_dynamic_power` may return NOT_SUPPORTED → -EIO).
- revert: `NVreg_EnableTegraIgpuRailGating=0` or boot the previous generation.

## 10. Harness result — gen with guarded patch 0013 boots clean, Rail-Gating Enabled

Booted `rnbi5mrl…-nixos-system-surface-ultra` (nixos-on-arm `2fd26af`,
`NVreg_EnableTegraIgpuRailGating=1`) — clean boot, no Oops.

```
/proc/driver/nvidia/gpus/*/power:
  Runtime D3 status:          Disabled by default
  Tegra iGPU Rail-Gating:     Enabled          <-- was "Disabled"
  Video Memory:               Active
  Video Memory Self Refresh:  Not Supported
  Video Memory Off:           Not Supported
  S0ix Power Management:      Platform Support: Supported / Status: Disabled

/sys/bus/pci/devices/000f:01:00.0/power:
  control=auto  runtime_enabled=enabled  runtime_status=active
  runtime_usage=1 (compositor holds it)  autosuspend_delay_ms=500
  runtime_suspended_time=223 ms (suspended briefly at boot)
  runtime_active_time=~148 s
```

What it proves:

- The C-side gate chain now executes end-to-end on `10de:2e03`:
  forced `supports_tegra_igpu_rg` → `nv_pci_tegra_pm_init()` (guarded) →
  `is_tegra_pci_igpu_rg_enabled = 1` → `/proc/.../power` reports Enabled.
- The 500 ms autosuspend delay from `nv_pci_tegra_pm_init()` is live, and the
  device *did* runtime-suspend once (223 ms) — the guarded path is benign.
- No `NVRM` runtime-PM errors in dmesg.

What it does NOT prove / next gate:

- `Runtime D3 status: Disabled by default` — the RM's dynamic power mode is
  still `NV_DYNAMIC_PM_NEVER` (`src/nvidia/arch/nvalloc/unix/src/dynamic-power.c:2983-2991`:
  mode NEVER + default regkey → "Disabled by default"), i.e. the RM-side
  runtime-D3 machinery is not engaged (it decides from GC6/GCOff support).
  The Tegra rail-gating path uses `dev_pm_genpd_suspend()` at system suspend
  (`nvidia/nv.c:4818`), so a genpd provider is still the missing piece for the
  actual rail cut; whether RM `FINE` mode is also required is the next question.
- Still no rail cut → no watt change expected. Pending: one suspend/resume
  cycle with the harness on (to confirm `nv.c:4818/4926` + `nv-clk.c:511`
  branches are benign) and `sudo ~/slu-sleep-watts.sh`.

## 11. Second harness failure — suspend never resumes (NULL ctrl in `nv_pmops_resume`)

After §10 booted clean, one `systemctl suspend` hung: the machine slept and the
power button did not wake it (hard reset needed). **Not** a power-button / EINT
regression, and not the old boot Oops.

Evidence: the last journal line of that boot is `PM: suspend entry (s2idle)`
(14:34:08), nothing after it, `/sys/fs/pstore` empty — i.e. suspend *entry*
succeeded and the Oops happened on the way *out*, before the kernel could log or
light the display.

Cause — the same `ctrl == NULL` pattern, in the resume half of the Tegra
rail-gating path (`nvidia/nv.c`, `nv_pmops_resume()`):

```c
bus  = pci_dev->bus;
while (bus->parent) bus = bus->parent;
bridge = to_pci_host_bridge(bus->bridge);
ctrl = bridge->dev.parent;          /* NULL on this ACPI platform */
...
dev->pm_domain = ctrl->pm_domain;   /* NULL deref on wake */
dev_pm_genpd_resume(dev);
pm_runtime_allow(dev);
```

§9 guarded `nv_pci_tegra_pm_init()`/`_deinit()`; this is a third site
(`nv.c:4934-4943`) that was missed.

Fix (nixos-on-arm `4042791`): guard `bus->bridge`/`bridge`/`bridge->dev.parent`
in `nv_pmops_resume()`; skip the `dev->pm_domain = ctrl->pm_domain` restore when
there is no controller device (`NVRM: no PCIe controller device; skipping
pm_domain restore`). `dev_pm_genpd_resume()` (NULL pm_domain → `-EINVAL`,
ignored) and `pm_runtime_allow()` still run.

Remaining unguarded `ctrl` uses: none — `grep -n ctrl nvidia/nv.c` shows only
the guarded sites (6262/6271/6274, 6320/6322/6325) and the new guard at 4934.

Harness stays enabled (`NVreg_EnableTegraIgpuRailGating=1`) so the next reboot
can retry the suspend/resume test.

## 12. Harness validated: clean s2idle suspend/resume with the flag on

Booted `yaanbmwk…` (nixos-on-arm `4042791`, `NVreg_EnableTegraIgpuRailGating=1`).
One s2idle cycle completed cleanly:

```
15:52:27 PM: suspend entry (s2idle)
15:52:36 PM: suspend of devices complete after 512.528 msecs
         PM: suspend-to-idle
         Timekeeping suspended for 6.532 seconds
         PM: resume from suspend-to-idle
15:52:36 PM: resume of devices complete after 1634.550 msecs
15:52:37 PM: suspend exit
```

No Oops, no NVRM errors; `/proc/driver/nvidia/gpus/*/power` still reports
`Tegra iGPU Rail-Gating: Enabled` after resume. The `nv_pmops_resume()` NULL-`ctrl`
guard (§11) is correct.

Status after the harness work:
- C-side gate chain validated end-to-end (flag → `nv_pci_tegra_pm_init()` →
  `is_tegra_pci_igpu_rg_enabled` → procfs Enabled; suspend/resume benign).
- `Runtime D3 status: Disabled by default` — RM dynamic power mode still
  `NEVER`; the actual rail cut still needs a genpd/SSPM provider.
- The 6.5 s sleep is too short for a watts number; a 2–5 min
  `sudo ~/slu-sleep-watts.sh` run gives the "before rail driver" baseline.

### §12 addendum — 455 s sleep with the harness on: 1.74 W, no regression

`sudo ~/slu-sleep-watts.sh` → `wall=455s  energy_delta=220mWh  avg=1.74W`.
Journal: `Timekeeping suspended for 449.690 seconds`, `PM: resume of devices
complete after 1595.516 msecs`, wake from IRQ 93 (power button), no errors.

1.74 W is **not** a regression — it's the short-sleep overhead:
`wall - suspended = 5.3 s` of awake time (suspend entry 0.5 s + resume 1.6 s +
shell/script) at ~15–20 W ≈ 20–30 mWh, i.e. ~0.23 W spread over 455 s.
`1.74 - 0.23 ≈ 1.51 W`, matching the 1.48 W baseline. (The 1.48 W figure came
from a 4634 s sleep where the same 5 s is negligible.) Wi-Fi
(`wlP9p1s0 up`, tailscale up) also adds ~0.14 W per the earlier `mt7925e`
measurement. For a clean comparison use a ≥30 min sleep.

## §13 Windows capture rounds 1–3 (2026-12-18, `scripts/windows/slu-gpu-*.ps1`)

Three elevated-PowerShell rounds against the live Windows install. Raw captures in
`/tmp/slu-gpu-ws/win/` (round 1 zip) and `C:\slu-gpu\` on the Windows partition.

### §13.1 The `!dd` correction — physical memory *is* readable

`dd <addr>` returns `????????` on this platform, which is what the earlier NVMe session
concluded was fatal. **`!dd <addr>` works** and returns real physical memory:

```
dd  0x1C87B000  ->  ????????
!dd 0x1C87B000  ->  00074000 0007403c 00000000 00000000
                    00000000 00000002 00000002 00000000
```

Length syntax is `!dd <addr> L<dwords>` (a bare number is ignored; default is 0x80 bytes).
`!pcitree` needs symbols that are unavailable offline (`Error retrieving address of
PciFdoExtensionListHead`) and `!pci 1 0 0` reads **segment 0 only** (`ffff:ffff bogus`).

### §13.2 Installed driver build (Windows Update, newer than the RE target)

| Component | Package | Version | Store folder |
|---|---|---|---|
| GPU (`10de:2e03`) | `oem195.inf` (`nv_surface_woa.inf`, class **Display**, *Declarative*) | **32.0.16.2124 = 621.24** | `nv_surface_woa.inf_arm64_85c9c14592c8187d` |
| `nvpep` (active) | `oem28.inf` | **2.30.0.0** | `nvpep.inf_arm64_4185d26e42bb7b29` |
| `nvpep` (stale) | `oem149.inf` | 2.27.0.0 | `nvpep.inf_arm64_976cdbc0d1cb3eeb` |
| `nvpcf` | `oem135.inf` | 32.0.16.1679 = 616.79 | — |

The static RE in §1–§12 was done against **616.00**; the running driver is **621.24**, and
`nvpcf` (platform) is 616.79. Any offset-level patch to `nvlddmkm` must be re-derived.

### §13.3 `nvpep\Parameters` — the registry block (and what is *not* in it)

Full dump in `03-nvpep-params.txt`. Real content:

- `CpuIdle\SuspendMode`: `Value=0x4f5349` ("OSI"), **`Offset=0x12ff00`**, len 4
- `DVFSRC`: `Value=0x1`, **`Offset=0x12fc00`**, len 4
- `SSPMCMFLOW`: `SspmCmdTimeout=0xea60` (60 s), `SspmBusyCmdTimeout=0x1f4` (500 ms)
- `HibernateSettings\SkipScmiFlag=1`
- `Wps\WpsSupport=1`, `WpsLlcContainmentSupport=1`, per-CPU `EffRank`/`PerfRank` tables (CLU0/CLU1)
- `SleepstudyFlags\EnableDebugInfo=1`, `DisablePCIeWakeSource=0`
- `Enum\0 = ACPI\NVDA6210\0` (count 1)

**There is no GPU-rail-gating knob in `nvpep\Parameters`** — no `EnableRuntimePowerManagement`,
no iGPU/GPU subkey. The runbook's "nvpep parameter block" item is closed: Windows gates the
rail via `nvlddmkm` runtime PM (`EnableRuntimePowerManagement=1` in the INF), not an nvpep
registry setting to mirror.

The two `Offset=` values do **not** resolve against either known base: `0x1C8B0000+0x12FF00 =
0x1C9DFF00`, `0x1C87B000+0x12FF00 = 0x1C9AAF00` — all four candidate addresses return
`Physical memory read failed`. The real base is still unknown.

### §13.4 Register windows read with `!dd` (D0)

- **SCPSYS `0x1C87B000`** (0x200 B): only four non-zero words — `+0x00=0x00074000`,
  `+0x04=0x0007403c`, `+0x14=0x2`, `+0x18=0x2`. Static in D0.
- **SSPM `0x1C8B0000`** (0x400 B): repeating 0x80-byte records, each
  `+0x04=1`, `+0x10=1`, `+0x14=8`, `+0x18=0x00020003`, `+0x20=0x0d`, `+0x24=0x20`,
  `+0x28=0x02010000`. Coarse 0x1000-stride sweep over the 0x20000 window: content only at
  `0x1C8B0000`, `0x1C8B1000` and `0x1C8C0000` (the latter only `+0x04=1`); all other pages zero.
- **ECAM segment 2 bus 0** `0xf320000000` reads fine; **bus 1** `0xf320100000` returns
  `Physical memory read failed`, so the NVMe config space is *still* uncaptured.

Root port `0002:00:00.0` (`10de:22ce`) full config space captured — the L1SS capability is at
**`0x1F8`**, not `0x238` as the earlier pci.sys-derived note said:

| reg | offset | value |
|---|---|---|
| L1SubCap | `0x1FC` | `0x00280a1f` |
| L1SubCtl1 | `0x200` | `0x0000500f` (PCIPM_L1.1/L1.2 + ASPM_L1.1/L1.2, T_CommonMode=80 µs, LTR_L1.2_Threshold=0) |
| L1SubCtl2 | `0x204` | `0x00000041` (T_PwrOn=80 µs) |
| LinkCap | `0x07C` | `0x0079dc45` (Gen5 x4) |
| LinkCtl | `0x080` | low16 `0x0042` (ASPM=L1 + common clock) |
| DevCtl2 | `0x098` | `0x00000426` (LTR_En=1) |
| LinkCtl2 | `0x0A0` | `0xd21e0042` |

Values match the earlier Linux-vs-Windows comparison; only the offset attribution was wrong.

### §13.5 PnP power caps — GPU is unremarkable, but its PCIe link is not

`CM_POWER_DATA` (56 B) fully decoded:

| device | caps | D1/D2/D3 latency | deepest sys wake |
|---|---|---|---|
| GPU `10de:2e03` | `0x09` = D0\|D3 | 0/0/0 | 0 |
| NVMe `15b7:5050` | `0x09` = D0\|D3 | 0/0/0 | 0 |
| RP `10de:22ce` | `0x99` = D0\|D3\|WAKE_FROM_D0\|WAKE_FROM_D3 | 0/2/100 | 5 |

The GPU and NVMe blobs are **byte-identical** — nothing in PowerData distinguishes them.

But: `DEVPKEY_PciDevice_SupportedLinkSubState` is **0 for the GPU**, 15 for the NVMe and
the root port; and the GPU link reports `CurrentLinkSpeed=1, CurrentLinkWidth=1`
(Gen1 **x1**, max x16) while the NVMe is Gen5 x4. Windows is aggressively power-managing
the GPU's PCIe link independently of the rail — a second knob worth chasing.

`MSPower_DeviceEnable` has 73 entries, **zero** of them PCI (all ACPI) — the GPU is not
PoFx-registered, so there is no D-state hint to read there.

### §13.6 Windows has no `NVDA8400` ACPI node

132 `ACPI\*` devices enumerated; the only NVIDIA PEP node is `ACPI\NVDA6210\0`. There is no
`NVDA8400`/SSPM device on the Windows side (also `NVDA8600` CCU, `NVDA8601`, `NVDA9221` GPIO
are present). SSPM is reached by `nvpep` directly, not as its own PnP device.

### §13.7 Still open

1. SSPM/SCPSYS **D3** state — the lid-close scheduled-task capture produced no file on two
   attempts (Windows defers the task out of Modern Standby). Needs a different trigger.
2. The real base for `nvpep`'s `0x12FC00` / `0x12FF00` offsets.
3. NVMe (`0002:01:00.0`) config space — ECAM bus 1 is unreadable.
4. GPU (`000f:01:00.0`) config space — segment `0x0f` ECAM base not yet known.
5. What `0x1C8B0000`'s repeating 0x80-byte records are (SCMI channel table?).

## §14 Windows capture round 4 (readability map + deep dumps + D3 sampler)

### §14.1 The readable physical window is *only* the two ACPI-declared ranges

256-probe readability map over `0x1C000000..0x1D000000` (0x10000 stride, `!dd` L1):

```
readable  0x1C870000..0x1C87FFFF   (SCPSYS, 64 KiB)
readable  0x1C8B0000..0x1C8CFFFF   (SSPM,   128 KiB)
unreadable: 253 of 256 probes
```

That is exactly the `_CRS` footprint already known from DSDT (`SSPM` =
`Memory32Fixed(0x1C8B0000, 0x20000)`), and it **rules out every candidate base** for
`nvpep`'s `0x12FC00`/`0x12FF00` registry offsets inside this 16 MiB window — including
`0x1C800000` (the first entry of the PEPD `_DSM` UUID `596ff91f` func 1 MMIO list), which
would have put them at `0x1C92FC00`/`0x1C92FF00`. Those pages are not mapped.

`nvpep.sys` 2.30.0.0 contains **no** hardcoded `0x1C8B0000` / `0x1C87B000` / `0x1C9DFF00`
constant (searched the 475 KB image for LE dwords), so the base is taken from a device
resource at runtime — consistent with the DMF mailbox vtable indirection noted in §2.5.
The offsets are therefore relative to an unknown mapping (likely the SCMI shared-memory
base at PEP ctx `+0x30`, not the mailbox MMIO).

### §14.2 The SSPM window *is* the SCMI shared memory (64 × 0x80-byte channel slots)

`!dd 0x1C8B0000 L0x1000` (0x2000 bytes) decodes to **64 identical 0x80-byte records**:

```
+0x04 = 0x00000001     +0x10 = 0x00000001     +0x14 = 0x00000008
+0x18 = 0x00020003     +0x20 = 0x0000000d     +0x24 = 0x0000001d
+0x28 = 0x02040100
```

`+0x20` onwards is the **0x38-byte SCMI message** described in §2.5 (6 command words at
`+0x20..+0x37`), which is the confirmation that this window is the *shared-memory slot
array*, not the mailbox register block. The same layout repeats on the `0x1C8B1000` page
(`+0x24 = 0x26` there). Values are **live** — `+0x24` read `0x20` (16:49), `0x1d` (17:03),
`0x26` (17:04) — so this is a firmware-updated status/message area, not static config.

The doorbell is **not** in this window: per §2.5 it is a 32-bit MMIO pointer at mailbox ctx
`+0x10` written with `1 << channel`. The SCPSYS block `0x1C87B000` (0x1000 B) has only six
non-zero dwords:

```
+0x0000 = 0x00074000   +0x0004 = 0x0007403c   +0x0014 = 0x00000003
+0x0018 = 0x00000003   +0x0C08 = 0x0000c810   +0x0C10 = 0x51e69774
```

`+0x14`/`+0x18` moved 2→3 between rounds 3 and 4, so they are live too. `+0x0C10`
(`0x51e69774`) reads like a free-running counter/timestamp.

### §14.3 D3 still uncollected

The round-4 sampler (12 × ~9 s, hidden PowerShell) captured **2 samples**: the pre-sleep
D0 state and an empty second sample — the process was frozen when the lid closed and the
script's `Read-Host` returned on resume. So no D0→D3 register diff exists yet.

Three approaches have now failed for D3 (scheduled task ×2, CPU-waking sampler ×1). The
remaining options are ETW/sleepstudy-based (`SleepstudyFlags\EnableDebugInfo=1` is set in
`nvpep\Parameters`, so nvpep already emits debug telemetry), or accepting that the rail
gate is only observable from the *Linux* side once a genpd provider exists.

### §14.4 Net effect on the roadmap

The two live unknowns in §2.5 are unchanged and are not reachable by further register
polling:

1. **SCMI command words** for the `HFRP_IGPU` / `IGPU` rail transition — no static
   immediates in `nvpep.sys`; must come from either a dynamic trace (ETW on nvpep) or from
   the MT8901 SCMI protocol definition.
2. **Doorbell offset** inside the mailbox register block — set through DMF vtable
   indirection, so it is a runtime value; the shared-memory slot array is now identified
   (§14.2), which removes one of the two unknowns in the *layout*.

Everything else in the Windows capture list is either closed or unreachable: driver build
(621.24 / nvpep 2.30.0.0), `nvpep` registry block, PnP power caps, root-port L1SS, D0
register baseline. ECAM bus 1 (NVMe) and segment `0x0f` (GPU) config space remain
unreadable — `!dd` works for segment 2 bus 0 only.

## §15 (a) — SCMI command words are firmware data, not driver code (REA/Ghidra 12.1.4, 2026-12-18)

REA's Ghidra provider now works on this arm64 host (12.1.4 + a locally built arm64
decompiler; see the `modules/home/suites/ai/default.nix` `reaGhidra*` derivations).
Analysis of the **installed** `nvpep.sys` 2.30.0.0 (`94422848…`) traced the SCMI send path:

- `FUN_1400470c0` — queues one SCMI command: writes **6 dwords** (`param_2..param_6`) into a
  0x38-byte-stride slot array (offsets `+0x24c..` / `+0x6ac..`), then signals the mailbox.
- `FUN_140017fc0` — thin wrapper forwarding the same 6 dwords.
- **7 callers**, and every one reads the 6 words from a **per-device struct**, e.g.
  `FUN_140021220`: `FUN_140017fc0(*(int*)(p+0x1c), *(u32*)(p+0x20), *(int*)(p+0x24), *(u32*)(p+0x28), *(u32*)(p+0x2c), *(u32*)(p+0x30))`.
  No literal protocol/message IDs anywhere on the call path — confirming §2.5's
  "no static immediates".

Where the table comes from:

- `FUN_1400052c0` parses a **TLV blob** into an array of **0xa8-byte entries** (count at `+4`,
  pointer at `+8`) — the per-device table (`[PEP+0x238]`, count `[PEP+0x234]`).
- The blob is fetched with `FUN_140075d60(..., tag 0x41504550)` — ASCII **"PEPA"** —
  which wraps `FUN_1400754b8` → `FUN_140074bc8` (the ACPI **`_DSM`** helper) and
  `FUN_140074e48` (tag filter).
- So the 6 SCMI words per device live in an **ACPI `_DSM` payload tagged "PEPA"**, i.e. in
  firmware/ACPI data — not in the driver and not in the registry.

**Consequence:** the remaining unknown in §2.5 is now bounded to *one* blob. To read it we
need the Surface's ACPI tables or the firmware dump:

- bare-metal Linux `/sys/firmware/acpi/tables` (or the earlier decompiled DSDT/SSDT, which
  were in `/tmp/slu-gpu-ws/acpi` and are gone);
- or `sensitive/slu-firmware.enc.yaml` — **cannot be decrypted on this WSL guest**
  (`~/.config/sops/age/keys.txt` is 0 bytes; no age key here).

Nothing in this finding requires Windows: it is a bare-metal-Linux (or key-holder) step.

**Bare-metal probe script:** `scripts/slu-pepa-probe.sh` (run as root on the `surface-ultra`
host) dumps `/sys/firmware/acpi/tables`, decompiles them, extracts the `\_SB.PEPD` `_DSM`
UUIDs, evaluates every (UUID, function) pair with ACPICA `acpiexec` and searches the
results for the "PEPA" TLV. Output lands in `/tmp/slu-pepa/` (see `summary.txt`).

## §16 (b) — the probe missed the 4th PEPD UUID; the TLV source is `516bb664` f1 (DPMT)

Ran `scripts/slu-pepa-probe.sh` on bare metal (2026-12-19, tables incl. SSDT7):

- **no literal "PEPA"** in any ACPI table (expected);
- the script's UUID regex only matched `ToUUID("…")` strings, so it found **3** PEPD UUIDs
  (`11e00d56…`, `596ff91f…`, `8e6af2d1…`); all 48 (uuid, func 0..15) probes returned only
  the already-known packages — no TLV, no `PEPA`.

### The missing UUID

The DSDT `\_SB.PEPD._DSM` has a **4th** branch, compared as a *raw 16-byte buffer* in
non-standard byte order — not `ToUUID`:

```
If ((Arg0 == Buffer (0x10) {
    0x51, 0x6B, 0xB6, 0x64, 0xF7, 0x38, 0x91, 0x33,
    0xC6, 0x89, 0x4F, 0xA2, 0x10, 0x91, 0x79, 0xAB }))   // = 516bb664-f738-9133-c689-4fa2109179ab
```

(`ToUUID("516bb664-…")` produces `64 B6 6B 51 38 F7 33 91 …` and never matches — which is
why a `ToUUID` probe returns `Buffer{0x00}`.)

Probing with the literal bytes:

- **f0** → `Buffer(1){0x03}` — functions 0 and 1 supported;
- **f1** → the **DPMT** (Device Power Management Table, 78 entries) — acpiexec returns
  `AE_BUFFER_OVERFLOW` for that package, but the DPMT is static ASL in `DSDT.dsl`
  lines 8425–9533.

`nvpep.sys` embeds exactly these UUIDs in `.rdata`: the raw-order `516bb664` bytes at
VA `0x14004c2a0` and `8e6af2d1` (ToUUID order) at `0x14004c2c0` — i.e. the driver passes the
raw buffer to `_DSM` (matches the "16-byte UUID from PEP ctx+4" note).

### The chain (headless Ghidra, `nvpep.sys` 2.30.0.0)

```
FUN_1400052c0  (build per-device table)
  └─ FUN_140075d60(ctx, 1, arg, &buf, &len, …)        <- "get blob"
       └─ FUN_1400754b8  →  FUN_140074bc8 (_DSM call, UUID at PEP ctx+4)
                         →  FUN_140074e48 (serialise _DSM result → TLV buffer)
  └─ parse TLV:  tag 0 → u32 at +0
                 tag 1 → count at +4, alloc count*0xa8
                 tag 3 → FUN_140004da8 (one 0xa8-byte entry)
                      index 0 → FUN_140003ef8  (string)
                      index 1 → FUN_1400040c8  (string)
                      index 2 → FUN_140004928  (nested: FUN_140004650
                                 StandbyConstraintSettings lookup, +0x90/+0x94/+0x98/+0xa0)
                      index 3 → FUN_140004298  (u32 < 3 → +0x18)
                                + FUN_140004400 (array of 0..2 → u32 array at +0xa0)
```

The 6 SCMI command words at `+0x1c..+0x30` are **not** written by those parsers — the next
step is `FUN_140074e48` (the TLV serialiser) to see how the DPMT package maps to the TLV and
where those words come from.

### Tooling

`nh os switch` installed Ghidra 12.1.4 (dotfiles `a10fc79`/`32c10db`) and updated
`~/.pi/agent/mcp-adapter.json`; the **running REA MCP server still has the old
`GHIDRA_INSTALL_DIR` (12.0.4)** → restart pi to use REA's decompiler. Headless
`ghidra-analyzeHeadless` (12.0.4, `/tmp/slu-gpu-ws/re/Decomp.java`) worked for everything
above.

## §17 (b) — the GPU is NOT SCMI-controlled by nvpep; the real gate is the RM's RTD3 chip-HAL property

Bare-metal probe + headless-Ghidra decompilation of `nvpep.sys` 2.30.0.0
(`FUN_1400052c0` → `FUN_140075d60` → `FUN_1400754b8` → `FUN_140074bc8` → `FUN_140074e48`,
then `FUN_140004da8` / `FUN_140007eb8` → `FUN_140007a50`).

### 1. The probe missed the 4th PEPD UUID — it is a raw-buffer compare

`\_SB.PEPD._DSM` has a branch on `Arg0 == Buffer(0x10){51 6B B6 64 F7 38 91 33 C6 89 4F A2 10 91 79 AB}`
= `516bb664-f738-9133-c689-4fa2109179ab` in **big-endian byte order** — not `ToUUID("…")`.
Probing with the literal bytes: **f0 → `Buffer{0x03}`** (functions 0 and 1),
**f1 → the DPMT** (76 entries; acpiexec hits `AE_BUFFER_OVERFLOW` returning it, but it is
static ASL in `DSDT.dsl` lines 8425–9533). `nvpep.sys` embeds the raw-order bytes at
VA `0x14004c2a0` (and `8e6af2d1` in ToUUID order at `0x14004c2c0`).

### 2. Per-device table: type comes from the DPMT's 4th element; SCMI words come from GDSC

- `FUN_1400052c0` parses the DPMT TLV into 0xa8-byte entries (`FUN_140004da8`):
  `+0x00` path string, `+0x08` name string, `+0x18` **type** (DPMT 4th element),
  `+0x90..+0xa0` nested constraints (`FUN_140004928` → `FUN_140004650` = the
  `StandbyConstraintSettings` registry lookup).
- **Type 2** entries get their 6 SCMI words from the **GDSC** ACPI method
  (`FUN_140007eb8` → `FUN_140007a50` parsing the `SRTP` TLV):
  `+0x1c`=SRTP[0], `+0x20`=SRTP[1], `+0x24..+0x30`=SRTP[2][0..3]
  (and `+0x64..+0x70` = SRTP[6][0..3] for the second transition).
- **The IGPU entry is type 0** (`\_SB.PCIF.RP0.IGPU` 4th DPMT element = `Zero`), and
  **GDSC has no branch** for `\_SB.PCIF.RP0.IGPU` or `\_SB.PCIF.RP0` (48 branches: USB/UBF/
  PCI*/RP0/DSP/I2C/SPI/COM3/ASD0/CNT0; `Else` → `SRTP[0]=0xFFFFFFFF`).

⇒ nvpep does **not** send SCMI commands for the GPU or its root port. The §15 "PEPA TLV"
lead is a dead end for the GPU: the SCMI command words are the GDSC/SRTP values and they
exist only for the USB/PCIe-RP/I2C/SPI/etc. devices.

### 3. The real Windows mechanism is nvlddmkm's own runtime D3

Windows gates the GPU via `nvlddmkm` runtime PM (`EnableRuntimePowerManagement=1` in
`nv_surface_woa.inf`) → D3hot, not via nvpep.

On Linux `/proc/driver/nvidia/gpus/*/power` says `Runtime D3 status: Disabled by default`
= `nvp->dynamic_power.mode == NV_DYNAMIC_PM_NEVER` with `DynamicPowerManagement` regkey
still at its default (3). Traced in `src/nvidia/arch/nvalloc/unix/src/dynamic-power.c`:

1. `rmReadAndParseDynamicPowerRegkey()` → regkey default, `supports_tegra_igpu_rg` forced →
   `option = NV_REG_DYNAMIC_POWER_MANAGEMENT_FINE` → `mode = FINE` →
   `nv_pci_tegra_pm_init()` succeeds → `is_tegra_pci_igpu_rg_enabled = TRUE`
   (hence `/proc/.../power` shows `Tegra iGPU Rail-Gating: Enabled`).
2. `RmInitPowerManagement()` (osinit.c:2423) → `RmCheckRtd3GcxSupport()` returns FALSE
   (GC6 and GCOFF are "Not Supported" per procfs) → `RmInitDeferredDynamicPowerManagement()`
   forces `mode = NEVER` → "Disabled by default".
3. With GC6/GCOFF unsupported, the deciding property is
   **`PDB_PROP_GPU_RTD3_RG_SUPPORTED`**, which the NVOC generated code
   (`src/nvidia/generated/g_gpu_nvoc.c`) sets TRUE only for chip HAL **GB10B | GB10C**
   (arch `0x1A`, impl `0xB`/`0xC`, HalVarIdx 61/62). **GB20B | GB20C** (arch `0x1B`,
   impl `0xB`/`0xC`, HalVarIdx 70/71) are excluded (same for `SC7_SUPPORTED`,
   `TRIGGER_PCIE_FLR`, `CLKS_IN_TEGRA_SOC`; `ATS_SUPPORTED` and
   `PREINITIALIZED_WPR_REGION` do include GB20B/GB20C).
4. If the chip were GB10B, RTD3 would be enabled and procfs would read
   `Enabled (fine-grained)`. It does not ⇒ the chip HAL is **not GB10B/GB10C** — most
   likely **GB20B** (`PMC_BOOT_42` arch `0x1B` impl `0xB`), i.e. the inferred
   `PMC_BOOT_0 = 0x1ab000a1` in §3 is probably `0x1bb000a1`.
   (Direct read of `PMC_BOOT_0/42` failed: `resource0` mmap → `EINVAL`,
   `/dev/mem` → `EPERM`/`EFAULT`; the diagnostic in patch 0014 prints `pmc_boot_42` from
   the RM.)

### 4. The RM is compiled from source — it is patchable

`Makefile`: `src/nvidia → nv-kernel.o → kernel-open/nvidia/nv-kernel.o_binary` (symlink).
So `src/nvidia/generated/g_gpu_nvoc.c` and
`src/nvidia/arch/nvalloc/unix/src/dynamic-power.c` are part of the open build.

### 5. Patch 0014 (nixos-on-arm `3900fc2`) — RG gate + diagnostic

- `dynamic-power.c`: `nv_rtd3_rg_supported(pGpu)` = `PDB_PROP_GPU_RTD3_RG_SUPPORTED` **or**
  `nv->supports_tegra_igpu_rg` (the latter only set when
  `NVreg_EnableTegraIgpuRailGating=1`); the 9 property reads go through it.
- `RmCheckRtd3GcxSupport()`: `nv_printf(NV_DBG_ERRORS, …)` line with `pmc_boot_42`
  arch/impl, `UNIX_DYN`, `GC6`, `GCOFF`, `LEGACY_GCOFF`, `RG`, `RG_eff`, `pr3`,
  `supports_tegra_igpu_rg`.

Expected after reboot: `dmesg | grep RmCheckRtd3GcxSupport` prints the real `boot42`
arch/impl and property values; if the RG override takes effect,
`/proc/driver/nvidia/gpus/*/power` should change from `Disabled by default` to
`Enabled (fine-grained)` (or fail differently — the diagnostic tells us which check).

## §18 Patch 0014 result — chip is **GB20B**, RTD3 now `Enabled (fine-grained)`

Booted `qmkjr9ky…` (nixos-on-arm `3900fc2`, patch 0014, `NVreg_EnableTegraIgpuRailGating=1`):

```
NVRM: RmCheckRtd3GcxSupport: boot42=0x1bba1000 (arch=0x1b impl=0xb)
      UNIX_DYN=1 GC6=0 GCOFF=0 LEGACY_GCOFF=0 RG=0 RG_eff=1 pr3=1 supports_tegra_igpu_rg=1

/proc/driver/nvidia/gpus/000f:01:00.0/power:
  Runtime D3 status:          Enabled (fine-grained)     <-- was "Disabled by default"
  Tegra iGPU Rail-Gating:     Enabled
```

- **Chip confirmed: `PMC_BOOT_42 = 0x1bba1000` → arch `0x1b`, impl `0xb` = GB20B**
  (the §3/§16 inference of `0x1ab000a1` / GB10B was wrong; GB20B is the same tuple as the
  DGX Spark `2e12`).
- The chip-HAL properties are exactly as predicted: `UNIX_DYN=1`, `GC6=0`, `GCOFF=0`,
  `LEGACY_GCOFF=0`, **`RG=0`** (GB10B/GB10C only) — so `RmCheckRtd3GcxSupport()` would
  have returned FALSE without the patch. With `RG_eff=1` (the `supports_tegra_igpu_rg`
  override) it passes and `dynamic_power.mode` stays `FINE` →
  **`Runtime D3 status: Enabled (fine-grained)`**.
- `runtime_status=active`, `runtime_usage=1` (compositor holds the GPU).

Next: a suspend/resume cycle (`sudo ~/slu-sleep-watts.sh`, sleep a few minutes) to see
whether the GPU now actually powers down during s2idle and what the watts do.

## §19 RTD3 enabled, suspend clean — but no watt change (rail still not cut)

One s2idle cycle on `qmkjr9ky…` (patch 0014, `NVreg_EnableTegraIgpuRailGating=1`):

```
Timekeeping suspended for 319.556 seconds   (wall=324 s -> ~4.4 s awake overhead)
PM: suspend of devices complete after 89.458 msecs
PM: resume of devices complete after 1296.604 msecs
NVRM: RmCheckRtd3GcxSupport: boot42=0x1bba1000 (arch=0x1b impl=0xb) ... RG=0 RG_eff=1
/proc/.../power: Runtime D3 status: Enabled (fine-grained) / Rail-Gating: Enabled
runtime_status=active usage=1 suspended_ms=252 (briefly at boot only)
```

`sudo ~/slu-sleep-watts.sh` → `wall=324s energy_delta=150mWh avg=1.67W`.
Adjusted for the ~4.4 s awake time (~20–30 mWh): `(150−25) mWh / 319.6 s ≈ 1.4 W` —
**the same as the 1.48 W baseline**. No Oops, no new errors.

Interpretation:

- The RM now accepts RTD3 and runs its RG standby path at suspend
  (`rm_power_management(STANDBY)` → `RmGcxPowerManagement` → `RmPowerManagement(NV_PM_ACTION_STANDBY)`),
  and `is_tegra_pci_igpu_rg_enabled=1` makes `nv.c:4818` call `dev_pm_genpd_suspend(dev)`.
- **But `dev->pm_domain` is NULL on this ACPI platform**, so `dev_pm_genpd_suspend()` is a
  no-op (`-EINVAL`) — nothing actually cuts the GPU rail. On Tegra that is the
  BPMP/tegra-pm-domain genpd; on this MT8901 there is no genpd provider.
- Also `runtime_usage=1` (compositor) means the GPU never runtime-suspends while the session
  is alive; `suspended_ms=252` is only the boot-time idle window.

⇒ Enabling RTD3/RG in the RM was necessary but **not sufficient**. The remaining piece is
the actual power-domain driver: a genpd (or direct hook) for the IGPU domain backed by the
MTK **SCPSYS** block (`0x1C87B000`, `+0x00=0x74000`, `+0x04=0x7403c`, `+0x14/+0x18=2/3`)
and/or the SCPSYS domain IDs from the PEPD `_DSM` (`HFRP_IGPU`=5, `IGPU`=0x15 in list #1;
`IGPU`=10 in list #2). Note the GPU is **not** one of nvpep's SCMI-managed (type-2) devices
(§17), so this has to be a direct SCPSYS/genpd driver, not an nvpep/SCMI clone.

## §20 Step 1: SCPSYS register access + the s2idle D3hot gap (patch 0015)

### SCPSYS debug module

`n1x-scpsys-dbg` (nixos-on-arm, debug-only, not auto-loaded): ioremaps a 64 KiB
MMIO window and exposes `/sys/kernel/debug/n1x_scpsys_dbg/{reg,dump}` (write
`<off> [<val>]` to `reg`, read `dump` for 64 words from the selected offset).
Needed because `CONFIG_STRICT_DEVMEM=y` blocks `/dev/mem` (`pread` → EFAULT,
`mmap` → EPERM/EINVAL, `resource0` mmap → EINVAL).

Dumps (Linux, awake):

- `0x1C870000..0x1C87FFFF` (the "SCPSYS" window): the `0x1C87B000` block matches
  the Windows D0 baseline — `+0x00=0x00074000`, `+0x04=0x0007403c`,
  `+0x14=1`, `+0x18=1`, `+0xBC08/0xBC10` = free-running counters. The rest of the
  window is busy (pages 0x4000-0xF000) and looks like SRAM/pointer data, not a
  small PWR_CON block.
- `0x1C800000` (first entry of the PEPD `_DSM` f1 MMIO list) → all zeros.
- `0x311C0000` — the **`MTK00055` (HFRP)** ACPI device (`_CRS`: 0x311C0000
  len 0x100, 0x311C0100/104/108/10C, 0x31270074, IRQ 0x324) — **no driver bound**
  (`/sys/bus/platform/devices/MTK00055:00` has no `driver`), reads all zeros.

Mainline `mtk-pm-domains` register model (for reference): per-domain `PWR_CON`
(`PWR_RST_B=0, ISO=1, ON=2, ON_2ND=3, CLK_DIS=4, SRAM_CLKISO=5,
SRAM_ISOINT_B=6`) + `PWR_ACK=bit30/ACK_2ND=bit31`; closest supported SoC is
MT8196/MT6991 — MT8901 is not in mainline.

Who consumes the PEPD UUIDs: only `nvpep.sys` has `516bb664` + `8e6af2d1`;
**no** Windows driver in the extracted set references `596ff91f` (the "Tumaz"
descriptor + SCPSYS domain lists) or `11e00d56`.

### The s2idle D3hot gap

With `NVreg_UseKernelSuspendNotifiers=1` (current config) the suspend is driven by
the PM notifier: `PM_SUSPEND_PREPARE` → `nv_set_system_power_state(IN_STANDBY)` →
`nv_suspend_devices(STANDBY)` → `nvidia_suspend(dev, STANDBY)` →
`gpuEnterStandby`; the later device `freeze` callback just bumps `suspend_count`.

For **suspend-to-idle** the PCI core's `pci_pm_freeze_noirq()` only saves state —
it does **not** call `pci_set_power_state(D3hot)` (unlike `pci_pm_suspend_noirq()`
for S3). And the nvidia driver never calls `pci_set_power_state` itself. So the
GPU stays in **D0** for the whole s2idle, while Windows' Modern Standby has it in
**D3hot** (sleepstudy: IGPU 99.9% inactive).

Patch 0015 (`a8bcb79`): in `nvidia_suspend()`, after `nv_power_management()`
succeeds and when `nv->is_tegra_pci_igpu_rg_enabled` (harness) and not
`is_procfs_suspend`, call `pci_set_power_state(pci_dev, PCI_D3hot)`. The PCI core
brings the device back to D0 + restores config in `pci_pm_thaw_noirq()` before the
resume path runs.

Test: reboot → `sudo ~/slu-sleep-watts.sh` (2–5 min) → compare with the ~1.4–1.5 W
baseline; also check `dmesg | grep 'NVRM'` for the D3hot error line.

## §21 Patch 0015 result: redundant — s2idle already puts the GPU in D3hot

Booted `nzinsbhz…` (patch 0015) and ran `sudo ~/slu-sleep-watts.sh`:
`wall=165s energy_delta=100mWh avg=2.18W` (159.7 s suspended → ~1.6 W adjusted
vs ~1.5 W baseline — no improvement).

dmesg showed the patch worked but also produced a warning:

```
nvidia 000f:01:00.0: PCI PM: State of device not saved by nv_pmops_suspend+0x0/0x48 [nvidia]
WARNING: drivers/pci/pci-driver.c:887 at pci_pm_suspend+0x1a4/0x1c0
```

Root cause of the redundancy: in this kernel `kernel/power/suspend.c`
`suspend_devices_and_enter()` calls `dpm_suspend_start(PMSG_SUSPEND)` for **all**
states including `PM_SUSPEND_TO_IDLE` (not `PMSG_FREEZE`). So the `.suspend`
callbacks run, and `pci_pm_suspend_noirq()` already does

```
if (!pci_dev->state_saved) {
    pci_save_state(pci_dev);
    if (!pci_dev->skip_bus_pm && pci_power_manageable(pci_dev))
        pci_prepare_to_sleep(pci_dev);   /* -> pci_set_power_state(D3hot) */
}
```

i.e. **the GPU already enters D3hot during s2idle without patch 0015**. The patch
only moved the D3hot call earlier (without `pci_save_state`, hence the WARN).

Reverted patch 0015 (nixos-on-arm `2d40ef1`); 0013 + 0014 stay.

⇒ **D3hot is not the ~1.1 W gap.** The GPU is already in D3hot during s2idle
(PnP caps `0x09` = D0|D3, no D3cold). The remaining hypotheses:

1. The GPU rail is still powered in D3hot (the SoC SCPSYS `HFRP_IGPU`/`IGPU`
   domain is never gated) — only a real rail cut (SCPSYS/genpd) would show it.
2. Or the gap is elsewhere (not the GPU at all) — needs a component bisect
   (e.g. s2idle with the nvidia driver unbound/desktop stopped).

## §22 GPU-unload test: the GPU is worth ~0.1–0.3 W, not the 1.1 W gap

Script `scripts/slu-gpu-unload-test.sh` (wrapper `~/slu-gpu-test.sh`, runs as a
systemd unit so it survives the display manager stopping) → log
`/home/kylepzak/slu-gpu-unload-test.txt`. Two suspends with the display manager
stopped (GNOME gone): first with nvidia loaded, then with nvidia unloaded.

| phase | wall | suspended | energy | raw avg |
|---|---|---|---|---|
| nvidia loaded (GPU D3hot) | 174 s | 169.6 s | 110 mWh | 2.28 W |
| nvidia unloaded (GPU D3cold) | 229 s | 225.2 s | 120 mWh | 1.89 W |

After the unloaded suspend the GPU reads `power_state=D3cold` (the platform
powered it off once no driver held it; with nvidia it is D3hot).

Subtracting the ~4.4 s of awake overhead (suspend entry ~0.6 s + resume ~2.3 s;
at ~30 W resume power ≈ 35 mWh) gives sleep-only ≈ 1.5–1.6 W loaded vs ~1.4 W
unloaded. Battery gauge resolution is 10 mWh, so ±0.1 W.

⇒ **The GPU (D3hot → D3cold) is worth ~0.1–0.3 W — not the ~1.1 W gap.**
SCPSYS rail gating of `HFRP_IGPU`/`IGPU` would recover at most ~0.2 W.

Other observations from the same run:
- device suspend is 0.58–0.69 s with GNOME stopped (the 4.16 s `dpm_suspend`
  in the earlier trace was GNOME's devices);
- `/sys/kernel/debug/pm_genpd/pm_genpd_summary` is **empty** (header only): no
  genpd provider is bound on this ACPI-booted system. The MediaTek SCPSYS power
  domains from the PEPD `_DSM` (596ff91f f3: ADSPSYS, SVPP1, HFRP_DISP,
  HFRP_DLA, HFRP_HDA, HFRP_IGPU=5, ..., SCPSYS=17, SPM_1, CAMSYS, IMGSYS,
  IGPU=0x15, PERISYS, ..., DISP_HW, AUDIO, ...) are **never gated by Linux**.
  On Windows the PEP gates them.

Next: (a) device-group bisect (audio/soundwire, camera, SD reader, wifi/BT) to
see whether any device contributes; (b) a SCPSYS/genpd driver for the ACPI
platform (domain table + `_DSM` 596ff91f f1 "Tumaz" descriptor registers).

## §23 Sub-1 W breakthrough: missing `linux-omarchy` Power Wrap PM patches (`0039`–`0045`)

Systematically comparing our live system and `nixos-on-arm` patches against
`ikegam/surface-ultra-misc` (`0.69–0.72 W`) and `omacom/omarchy-pkgs`
(`linux-omarchy-aarch64`) found that **all 14 MediaTek peripheral controllers**
(4× `NVDA8000` xHCI, 3× `NVDA0210` SPI, 7× `NVDA0200` I2C) were missing their
Power Wrap suspend/resume patches (`1092`–`1095`, `1097`, `1098`).

Ruled out first (all inside 100% hardware DRIPS via SPM SYSRAM `0x12F000`):
- RT1320 speaker amp LDOs (`surface-ultra-amp-sleep` holding GPIO `47=0, 74=0` low)
- USB4 tunnel root ports (`000b/000c/000d:00:00.0` in `D3cold` after dropping `10de:22cf` udev pin)
- USB4 host routers (`NVDA8100:00..02` unbound)
- Wi-Fi / BT radios (`rfkill block all`) and PCIe ASPM (`powersupersave`)
- `osi-idle` and `sapd-lps0` (upstream hits `~0.7 W` with both off)

Shipped in `nixos-on-arm` (`ecc3ec7` + `fd37b67`):
- `0039` (`omarchy 1092`): `xhci-mtk-v2` ACPI/Power Wrap PM (`ip-sleep 1/0`); bumped `U3_CLK_WAIT_MS` `10 → 100` ms after `NVDA8000:01` (`\_SB_.USB1`) timed out at early boot
- `0040` (`omarchy 1093`): `XHCI_DELAY_BEFORE_CRS` quirk
- `0041` (`omarchy 1094`): `spi-mt65xx` ACPI & Power Wrap PM (`NVDA0210:00/01/02` → `suspended`)
- `0042` (`omarchy 1095`): `i2c-mt65xx` Power Wrap suspend/resume (`NVDA0200:00..06`)
- `0044` (`omarchy 1097`): `xhci-plat` firmware-managed USB without SSPM
- `0045` (`omarchy 1098`): gate SSPM-dependent ACPI paths
- `surface-ultra-amp-sleep` + `SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "false"` (systemd 260.5 froze `user.slice` before `system-sleep`, deadlocking `mtk_sdw_mc` unbind)
- Dropped unconditional `10de:22cf` `power/control="on"` udev rule

Skipped: `0043` (`omarchy 1096`, conflicts with local `0020`/`0038` EINT wake vetoes),
`0046` (`omarchy 1105`, needs newer `nhi_platform.c`).

Measurements (`sudo ~/slu-sleep-watts.sh`, all 100% DRIPS, woken by IRQ 93):

| config | wall | energy | raw avg | est. sleep-only |
|---|---|---|---|---|
| Baseline (amps on, USB4 `on`) | 539–1298 s | — | 1.48–1.78 W | ~1.53–1.64 W |
| `0039`–`0045` (3/4 xHCI bound; `:01` timed out) | 382 s | 150 mWh | 1.41 W | ~1.09 W |
| **`0039`–`0045` + `U3_CLK_WAIT_MS=100` (4/4 xHCI)** | **1429 s** | **360 mWh** | **0.91 W** | **~0.82 W** |

Hardware counter check on the `1429 s` sleep:
- `DRIPS: time=1424.71s entries=1` (100.0% residency vs `Timekeeping suspended for 1424.710 seconds`)
- All 4 xHCI controllers logged `ip-sleep 1` / `ip-sleep 0`
- `amp-sleep` restored `DSP FW on 2/2 amps after 9 s`

⇒ **Remaining gap:** `~0.10–0.13 W` to `ikegam` (`0.69–0.72 W`), and **`~0.46 W`** to Windows (`0.356 W`).
The `~0.46 W` gap to Windows is dominated by the ungated MediaTek SCPSYS power domains
(`pm_genpd_summary` is empty; Windows' `nvpep.sys` gates them directly).

## §24 Tumaz SYSRAM verification, `HFRP` lead, and upstream status

Read-only verification via `n1x_scpsys_dbg` (`base=0x1C870000 size=0x10000`) plus
two-agent analysis of `/tmp/acpi_lpi/DSDT.dsl`, `SSDT4.dsl`, and public N1X/MediaTek work:

### `0x1C870000..0x1C87FFFF` is telemetry/SWPM SYSRAM, not `PWR_CON`
- `0x1C87B000` reads `0x00074000` and `0x1C87B004` reads `0x0007403C` — offsets
  relative to `0x1C800000` pointing to `0x1C874000` and `0x1C87403C` (matches
  `_DSM 596ff91f` f1's `0x1C874004` / `0x1C874040` and `0x3C` delta).
- Live read-only dump of `0x1C874000` (selected words):
  ```text
  0x4004 0x00000001   0x4008 0x001242c8   0x400c 0x00074080
  0x4010 0x000000a9   0x4014 0x00000015   0x4018 0x0000003a
  0x401c 0x00000041   0x4020 0x00000038   0x4024 0x00000039
  0x4028 0x0000003b   0x402c 0x00000038   0x4030 0x00000039
  0x4034 0xce336575   0x403c 0x00000001
  ```
  `0x4010` matches `f1[10] = 0xA9` and `0x4014` matches `IGPU = 0x15` — this is a
  firmware-owned descriptor/telemetry struct, **not** a mainline `mtk-pm-domains`
  `PWR_CON` register block. Do **not** blindly write to `0x1C87B000` or `0x1C874000`.
- `0x1C873800` (`acpi-asd-swpm-data-base`, len `0x800`) reads all zeros;
  `0x1C871E00` (`PEPD.PSLI`) reads `0x00000004`; `0x1C87BC08 = 0x0000c7fc`,
  `0x1C87BC10 = 0x5c0146ac`.

### Additional ACPI nodes & upstream check
- **`HFRP` (`MTK00055`, no Linux driver bound):** `0x311C0000` (len `0x100`),
  `0x311C0100..0x10C`, `0x31270074`, IRQ `0x324` (`DSDT.dsl:15778-15825`).
- **`f3` / `f4` sub-packages** (`DSDT.dsl:9610-10468`): 3 sub-packages in `f3`
  (64 / 56 / 57 entries) and 4 in `f4` covering `HFRP_IGPU`, `IGPU`, `SCPSYS`,
  `CAMSYS`, `IMGSYS`, `DISP_HW`, `AUDIO`, etc.; `f2` defines 7 HW rails
  (`DDREN`, `APSRC`, `EMI`, `BUSPLL`, `INFRA`, `SRCCLKENA/26M`, `VCORE`).
- **Public Linux status:** No public `0x1C87B000` / `0x1C874004` docs, no public
  MT8901 `mtk-pm-domains` / `scpsys` ACPI driver, and no public sub-`0.7 W` N1X
  `s2idle` result (best public: `~0.77 W` ProArt, `0.69–0.72 W` `ikegam`).

### Next steps for the `~0.46 W` gap (`~0.82 W` → `0.356 W`)
1. Re-run `~/slu-gpu-test.sh` (with `0039`–`0045` active) to measure the exact
   `IGPU`/`HFRP_IGPU` share (`D3hot` vs unloaded `D3cold`).
2. Diff `0x4000`, `0xb000`, and `0xbc00` across one `s2idle` cycle (read-only).
3. Investigate `HFRP` (`MTK00055` at `0x311C0000`) / real SCMI or `nvpep.sys`
   power-domain gating path.

## §25 Offline RE diff: `nvpep.sys` vs Linux `mtk_pwrap` (`0019` + `0032`)

38-minute steady-state Linux baseline confirmed after `0039`–`0045` + `U3_CLK_WAIT_MS=100`:
- `wall=2287s  energy_delta=570mWh  avg=0.90W` (`~0.84 W` sleep-only).
- GPU D3hot vs D0 re-test: `nvidia` loaded `1.24 W` raw (`~0.63–0.81 W` sleep-only) vs
  unloaded left in `D0` at `2.73 W` (`+1.5 W`).
- Note: probing unpopulated `USB3`/`USB4`/`ASD0`/`CNT0` via `pwrap_dev_probe` sysfs hits
  10 s `SSPM_CI` timeouts (`-110`) and wedges the mailbox until reboot — do **not** probe
  unpopulated DPMT devices live.
- `0028` explicitly dropped `mtk_pwrap_dev_suspend()` for `UBF0..2` because SSPM power-on
  does not restore boot firmware setup until next reboot.

Static RE diff of `/tmp/slu-gpu-ws/re/nvpep.dis` (`DMF_Scmi_Tinysys_Common_Set` at
`0x1400470c0`, wrapper `0x140017fc0`) against `0019` + `0032`:

1. **`sys_trans=0` vs `sys_trans=1`:** `nvpep.sys` packs `sys_trans` into bits `[7:0]` of
   SCMI `feat_id=0x0D` `w2`. Linux `0026` (PCIe) passes `sys_trans=1`, but **USB (`0039`),
   SPI (`0041`), I2C (`0042`), and Audio (`0021`) all pass `sys_trans=0`**.
2. **`BestPerf = 4` (`0x1C871E00`) never lowered on `s2idle`:** `0019` writes `4` at probe
   and never clears/restores it on suspend.
3. **`mtk_pwrap_com_idle()` / `com_active()`:** exported by `0019`, zero kernel callers.
4. **Missing `WPS` / `PerfRank` SCMI Set (`0x14002c7f8`)** and missing `PEPD` methods
   (`PSHI`/`PSLI`/`PSSR`/`CKSR`/`GWPS`/`ELST`) / `596ff91f` + `8e6af2d1` `_DSM` calls.
5. **No SCMI `0x0D` / `GDSC` path** for `\_SB.PCIF.RP0` / `IGPU` (`0019` demotes both to
   `CTRL_NONE`).

## §26 `0047` (`PSSR`) overnight breakthrough, `NO_HZ_IDLE`, awake-idle floor, and polish fixes (2026-12-22)

### 1. `0047-power-wrap-send-pssr.patch` — `s2idle` drops to **`0.76–0.77 W` raw**
Automated logging via `/etc/systemd/system-sleep/slu-sleep-log` → `/var/log/slu-sleep.log`
(`~/slu-sleep-watts.sh report`). Overnight run on battery (`00:08–08:10`, all `Discharging->Discharging`):

| window | wall | dE | raw avg | notes |
|---|---|---|---|---|
| `00:08 → 02:08` | 7204 s (2.00 h) | 1550 mWh | **0.77 W** | `Timekeeping suspended 7201.263 s` |
| `02:08 → 04:09` | 7206 s (2.00 h) | 1540 mWh | **0.77 W** | `Timekeeping suspended 7200.858 s` |
| `04:09 → 06:09` | 7206 s (2.00 h) | 1530 mWh | **0.76 W** | `Timekeeping suspended 7200.962 s` |
| `06:10 → 08:10` | 7205 s (2.00 h) | 2400 mWh | 1.20 W | outlier — only 2 journal lines, stayed asleep `7201.219 s` (likely gauge calibration step or EC blip) |

- **−0.13 W / 14%** below the `0.90 W` raw baseline (matches ProArt `~0.77 W`, close to `ikegam` `0.69–0.72 W`).
- **Wake timer overhead:** `wakeTimerPeriod = 7200` woke the laptop 3× overnight, each staying awake ~40 s at ~30 W (`330`, `340`, `350 mWh` = **`1,020 mWh`** total; `fwupd` and `slu-bcachefs-snapshot` also fired in those windows). Lengthened `wakeTimerPeriod` to **`28800` (8 h)** in `systems/aarch64-linux/surface-ultra/default.nix`.
- Overall overnight `00:08 → 08:10`: `90.33 Wh → 82.29 Wh` (`8.04 Wh / 8.04 h = 1.00 W` incl. wakes + outlier).

### 2. `CONFIG_NO_HZ_IDLE=y` (`nixos-on-arm` `634f4ee`, booted `66bm45g9p…`)
- Switched from `CONFIG_NO_HZ_FULL=y` (empty `nohz_full=`) to `NO_HZ_IDLE=y` / `NO_HZ_FULL=n`.
- **Timer IRQs dropped >70%:** `~5,220/s` (`3,640` broadcast + `1,580` `arch_timer`) → **`~1,432/s`** (`312` `arch_mem_timer` + `1,120` `arch_timer`). CPU `94.6–95.6%` idle.
- **`LPI-5` and `LPI-6` remain `usage=0` by firmware design:** ACPI sets `residency = 4294967295` (`UINT32_MAX`), gating them to `s2idle` only. `LPI-4` (`lat=967 µs, res=2635`) is the deepest runtime idle state.

### 3. Awake-idle power floor (`~15.8 W` non-backlight, non-GPU)
Backlight sweep on battery (`Discharging`, CPU `95.6%` idle):

| brightness | readings (W) | avg | GPU (`P8`) | Δ vs `1/100` |
|---|---|---|---|---|
| `1/100` | 16.75, 16.56, 16.44 | **16.6 W** | 0.83 W | baseline |
| `50/100` | 18.97, 19.30, 19.53 | **19.3 W** | 0.90 W | +2.7 W |
| `100/100` | 23.91, 24.69, 25.63 | **24.7 W** | 0.95 W | +8.1 W |

Backlight is normal (~8.1 W full scale). Subsequent awake-idle tuning (`brightness=25`, `Discharging`, GPU `0.81 W`, CPU ~95% idle):

| step | avg draw | Δ vs baseline |
|---|---|---|
| Baseline (`balanced`, ASPM `default`, USB4 `on`) | **19.0 W** | — |
| `+ power-saver` | 18.6 W | −0.4 W |
| `+ pcie_aspm.policy=powersupersave` (persisted) | **17.5 W** | **−1.5 W** (−1.1 W step) |
| `+ NVDA8100:0[0-2]` `power/control=auto` (persisted, all `suspended`) | **16.2 W** | **−2.8 W** (−1.3 W step) |
| Post-reboot settled (`NO_HZ_IDLE` + ASPM + USB4) | **13.8–14.6 W (14.2 W avg)** | **−4.8 W (~25%)** |

Ruled out (no significant awake saving):
- Display refresh rate (`VRR` vs `60 Hz`: no notable change).
- NVMe (`Sandisk Optimus GX Pro 8100 4TB`): `APSTE` enabled → `PS3` (`0.050 W`; `0.145 W` idle max).
- Wi-Fi/BT (`mt7925e` `disable_aspm=N`; `rfkill block all`: `14.2 → 15.4 W`).

Remaining awake-idle suspects:
- No `devfreq` (`/sys/class/devfreq/` empty) — no DRAM / interconnect clock scaling.
- No `genpd` / SCPSYS (`pm_genpd_summary` empty) — MediaTek power islands stay on while awake.
- `IPI4` timer broadcast storm (`3,507/s`) waking `cpu0` out of `LPI-4` ~221×/s.
- Camera island `NVDA8600:00` (`surface-ccu-boot`, `runtime_status=unsupported`) and `RT1320` amps (GPIO `47/74` held `output` while awake).
- **`power-profiles-daemon` boot race fixed (`after = lib.mkForce [ "basic.target" ]`).**
- **`NVDA8100:0[0-2]` udev rule:** updated to `ACTION=="add|bind"` (persists `auto`/`suspended` across reboots).
- **`TEO` + `HZ_100` (`nixos-on-arm` `ee2d277`, `cpuidle.governor=teo`):** broke the `menu` + `HZ_250` + `LPI-4` (`2.635 ms`) feedback loop!
  - `IPI4` timer broadcasts: `3,618/s` → **`9/s` (−99.75%)**
  - `cpu5` (P-core) `LPI-4` entries: `496 / 2s` (`248 Hz`) → **`43 / 2s` (`21.5 Hz`, 100% residency)**
  - Hard IRQ (`hi`): `1.6%` → **`0.4%`**, CPU **`98.0%` idle**
- **`n1x-epp-profile` per-profile freq caps (`nixos-on-arm` `c336f7e`):** firmware ignores `EPP 255` for boost ceilings, so added explicit `scaling_max_freq` caps (`power-saver`: E `1.8`/P `2.0 GHz`; `balanced`: E `2.4`/P `3.2 GHz`; `performance`: full `2.8`/`4.0 GHz`). Verified **`−6.4 W`** under active load (`37.9 → 31.5 W`).
- **Verified steady-state awake idle (`bri=25`, `Discharging`, 10 s `energy_now` delta):** **`14.0 W`** (`40 mWh / 10 s`; GPU `0.78 W`, CPU `98.0%` idle). *(Note: `7.19 → 13.5 W` right after unplugging AC was EC battery-gauge smoothing.)*
- **`0048` `PSLI` + `PSHI` mirror (`nvpep.sys` `0x14002c190`):**
  - `PSLI` (`0x1C871E00`) `4 → 0`: **`−0.97 W`** (`15.06 → 14.09 W`, GPU `0.77 → 0.55 W`).
  - `PSHI` (`0x051CC4DC` = `PSHI + 0xD8`, CPU0 CPPC slot tail) `4 → 0`: **`−0.61 W`** (`15.48 → 14.87 W`); `PSHI = 1` dropped GPU to `0.51 W`.
  - No direct `DDREN`/`EMI`/`DVFSRC`/`VCORE` MMIO writes exist in `nvpep.sys` (all firmware-managed).
- **Camera island (`NVDA8600:00`, `0006-ccu-power-sysfs.patch`) & RT1320 amps ruled out at awake idle:**
  - RT1320 amps (GPIO `47/74`): `14.47 W` (on) vs `14.50 W` (off) — **`0.0 W`**.
  - Camera island (`ccu_power` `0` vs `1`, reverse-order 10 s `energy_now`): **`40 mWh / 10 s` (`14 W`) both ways** — `< 0.2 W`.
- **Panel / display engine breakthrough (`DPMS Off` test):**
  - `dpms=On` (`bri=25`, `gpu=0.81 W`): **`15.25 W`** (`10 s dE = 40 mWh`).
  - `dpms=Off` (`gpu=0.81 W`): **`12.64 → 8.51 W`** (still falling — **`> −6.7 W`**!).
  - The **`3270×2180` PixelSense Ultra mini-LED panel + eDP link + display engine** eats **`~5.4–6.7 W`** even at `bri=1–25` (no eDP PSR exposed in NVIDIA `620.85.02`); the headless awake SoC + DRAM floor is **`~8 W` or less**.

### 4. Vulkan Video, DWT, thermals, and other fixes
- **Firefox Vulkan Video** (removed `nvidia-vaapi-driver` + `LIBVA_DRIVER_NAME`/`NVD_BACKEND`/`MOZ_DISABLE_RDD_SANDBOX`): pure `libvulkan.so.1`, no `libcuda`, RDD sandbox ON. GPU auto-scales to **`P8 @ 1046/442 MHz (1.01 W)`** idle and **`P4 @ 1072–1111/442 MHz (1.39–3.43 W, dec=39–49%, RDD<1.5%)`** during YouTube. Open follow-up: `av01` playback lags (test `direct-export=false` / `vp9`).
- **Touchpad DWT root cause (`nixos-on-arm` `26afba8`):** I2C keyboard `MSHW0794:00 045E:0CC7` lacked `AttrKeyboardIntegration=internal`, so libinput never paired it with the touchpad for disable-while-typing. Added and verified live; testing in daily use.
- **EC fan curve note:** during 20-core kernel compile (`acpitz` `97.5–97.8°C`, `performance`), `surface_fan` oscillates `3235↔3375 RPM` (`cooling_device0` already `1/1`, no PWM sysfs node — EC-controlled, quieter than Windows). All cores still request 100% max (`2808` E / `4004` P MHz), `cooling_device1..20` at `0/3`.
- **`btop`:** set `freq_mode = "range"` in `~/.config/btop/btop.conf` (shows `2.8 GHz - 4.0 GHz` instead of `cpu0`-only).
- **`visage-hello`:** `object-select-symbolic` checkmark verified working.
- **`loft`:** cherry-picked `fix/bulk-list-loop` onto `27005ce`, pushed **`0ae311c`** to `main`, deployed and `active`.

- **`0049` (`PCI: mtk-pwrap: root-port SCMI_COM_IDLE`, `nixos-on-arm` `c6e6631`, `dotfiles` `026291a`, 2026-12-23):**
  - Decoded `nvpep.sys` `SCMI_COM_IDLE` (`0x1400225c8`) and callers (`0x140022a98` sync, `0x14002582c` work-item type 5); payload matches `mtk_pwrap_com_idle()` / `mtk_pwrap_com_active()` byte-for-byte.
  - Cross-referenced `DSDT.dsl` `GDSC` (`SRTP[4] = 0x03000000` on 45/48 devices) with `DPMT` (`comp_count = 1, device_state = 0`): the populated devices on this laptop are **`\_SB_.PCI6.RP0_`** (`0006:00:00.0`, Realtek SD `10ec:525a`, `dev_id=0x10`) and **`\_SB_.PCI9.RP0_`** (`0009:00:00.0`, MT7925 Wi-Fi 7 `14c3:7925`, `dev_id=0x13`). `pci-mtk-pwrap.c` previously only probed host bridges (`\_SB_.PCI6`, `\_SB_.PCI9`), which have `enable=0, comp_count=0`, leaving `mtk_pwrap_com_idle()` with zero kernel callers.
  - Verified clean boot (`pwrap com_idle enabled` for both), zero `pwrap`/`scmi` errors, Wi-Fi `UP, LOWER_UP` on wake.
  - **All-time Linux `s2idle` records (`~/slu-sleep-watts.sh report`, `Discharging->Discharging`):**
    - `2026-12-22T23:12:40` (`0047` + `0048` + `TEO` + `HZ_100` + `wakeTimerPeriod=28800`): `28,811 s` (`8.00 h`), `6,060 mWh` = **`0.76 W` raw** (single wake burst: `190 mWh`, down from `340 mWh`)
    - `2026-12-23T07:13:30` (same): `7,219 s` (`2.01 h`), `1,460 mWh` = **`0.73 W` raw**
    - **`2026-12-23T10:41:30` (`+ 0049`):** `11,902 s` (`3.31 h`), `2,250 mWh` = **`0.68 W` raw** (`−0.05 to −0.08 W`, **`−0.22 W`** vs pre-`0047` `0.90 W`, now **`~0.32 W`** above Windows `0.356 W`!)
    - `2026-12-23T20:21:50` (`+ 0050`, `PCIB/C/D.RP0_` D3): `3,801 s` (`1.06 h`), `780 mWh` = **`0.74 W` raw** (`~0.69 W` sleep-only after `~50–60 mWh` suspend/resume overhead — ~`0.0 W` delta vs `0049`, since those empty tunnel root ports already sat under `0026`-gated host bridges).

## §27 eDP panel power / PSR / Panel Replay / ALPM investigation (2026-12-22, offline only)

Read-only static audit of Linux `nvidia-open` 620.85.02, Windows `nvlddmkm.sys` 616.00
(`nv_surface_woa.inf`), and `n1x-edp-backlight`. No hardware touched, nothing switched.
Raw RE artifacts and decompilation dumps live only in the git-ignored
`local/slu-gpu-ws/psr/` (see `win-nvlddmkm-display-re.md`, `open-620-psr-audit.md`).

### 1. Open `nvidia-open` 620.85.02 — PSR/PR/ALPM code exists, never enabled
- The full DisplayPort library PSR / Panel Replay / ALPM implementations **are in the open tree**
  and compiled into `nv-modeset-kernel.o_binary` (`src/common/displayport/src/dp_deviceimpl.cpp:1873-2385`,
  `dp_configcaps.cpp:2870-3150`; symbols survive `--gc-sections`).
- NVKMS **never calls any enabling API**: only `ConnectorImpl::processNewDevice` reads caps
  (`getPanelReplayCaps` `dp_connectorimpl.cpp:923`, `getAlpmCaps` at `:934`) and error IRQs call
  `readPanelReplayError`. `setPanelReplayConfig`, `updatePsrLinkState`, `setAlpmConfig`,
  `updatePsrConfiguration`, `readPsrState` have **no callers outside the DP library/vtable**
  (verified by source grep and by `.rela`/`CALL26` scan of the shipped open object).
- NVKMS DPMS off/on (`nvRmSetDpmsEvo` → `nvDPDeviceSetPowerState` → `DeviceImpl::setPanelPowerParams`)
  only writes DPCD `0x600` (SET_POWER D0/D3) and optionally `0x119`; no PSR/PR/ALPM register is
  written. DP regkey database (`dp_regkeydatabase.h`) has **no** PSR/PR/ALPM/luminance knob.
- Open RM source has `NV0073_CTRL_CMD_PSR_GET_SR_PANEL_INFO` (`0x731602`, `ctrl0073psr.h`) but no
  implementation in `src/nvidia/src` (only NVOC stub); `0x731341` DP AUXCH impl is likewise
  not in the open C (present in shipped RM binary/firmware).

### 2. Windows `nvlddmkm.sys` — same DP library, plus KMD policy wrappers
- Contains `CPanelSelfRefresh` and `CPanelReplay` classes (vtables + `setSrState`/`updateSrConfig`/
  `waitSrTargetState`, factory) that drive the same DPCD registers: PSR `0x170`/`0x2008`/`0x2006`/
  `0x2009`, Panel Replay `0xB0`-`0xB5`/`0x1B0`/`0x1B1`/`0x11A`/`0x2020`/`0x2022`/`0x2024`,
  ALPM `0x2E`/`0x116`/`0x200B`. No named regkey enables/disables PSR/PR/ALPM — gated by panel
  DPCD caps + internal feature bits.
- Windows **does** program luminance DPCD `0x720`/`0x721`/`0x734-0x736` via AUX writes
  (same registers `n1x-edp-backlight` uses); no string "luminance", only code immediates.
- Surface INF regkeys (`EnableRuntimePowerManagement=1`, `PCIEPowerControl=0x35`,
  `RmDisableEdpBlOnlyWithHeadShutdown=1`, `RmDispEnableDpTunInsertExtra8b10bSetLink=1`,
  `RmBug5424005War/6028997=1`, `R590WOA_*`, deletes `RMUseAggressiveGC6`) are all present in
  **closed Linux RM** `nv-kernel.o_binary` except `R590WOA_*` (Windows-only UTF-16) — none are
  read by open-source RM; they live in proprietary display code/GSP.
- `RmDispLowPowerFeatures`, `RmDispEnableMtcmosCache`, `RmDispEnableMtcmosPowerdownOnPd`,
  `RMOnDemandVBlank`, `RMEdpPowerOnToMLTimeMs`, `RmEdpBlenByAuxEnable` exist only in closed
  RM + Windows, absent from open source.

### 3. Implementation / next steps (offline)
- **`nvdriver`**: added `OPEN_ADMITTED_PRODUCTS` (`0x2e03`, `0x2e06` → OpenOnly, N1X names) in
  `src/nvidia/src/hardware.rs` + `device_name` override + admission/product fallback + test
  (`hardware::tests::n1x_surface_laptop_ultra_admitted_and_named`); `cargo test -p nv-rs-core --lib hardware::`
  19/19 pass, `cargo fmt` clean. Pinned 580.178.04 `PRODUCTS`/`device_names` untouched.
- **Read-only DPCD probe** written to `local/slu-gpu-ws/psr/n1x-dpcd-probe.py` (same RM
  0x731341 AUX path as `n1x-edp-backlight`; reads caps/PSR/PR/ALPM/luminance regs, writes nothing).
  Run later on battery with `sudo python3 ...` before changing anything.
- **What Linux could enable (needs hardware test, not yet done):** PSR/Panel Replay/ALPM are
  implemented in open DP lib but unexposed; exposing them requires a kernel-side hook
  (e.g. NVKMS call to `DeviceImpl::setPanelReplayConfig` / `updatePsrLinkState` or a userspace
  AUX write like `n1x-edp-backlight`) — blocked on reading the panel's real DPCD caps
  (`0xB0`, `0x70/0x71`, `0x2E`, `0x170`). Luminance mode `0x721` already handled by
  `n1x-edp-backlight`; no new open regkey path exists for closed RM display knobs.

### §27 addendum — read-only DPCD probe on the live panel (2026-12-22, `sudo python3 local/slu-gpu-ws/psr/n1x-dpcd-probe.py`)

`nvidia-open` 620.85.02 live, `DPCD rev 1.4`, `eDP 1.5`, link `0x1e` (HBR3) x4, link status `0x77`.
The panel **does advertise** PSR, Panel Replay and ALPM; all are currently disabled:

| DPCD | value | meaning |
|---|---|---|
| `0x00070` PSR version | `0x04` | PSR version 4 (>2 ⇒ PSR2 + SU path) |
| `0x00071` PSR cap | `0x7a` | LT not needed, 55 µs setup, Y-coord required, gran required |
| `0x00170` PSR config | `0x00` | sink PSR disabled |
| `0x02008` PSR state | `0x00` | inactive |
| `0x000B0` PR cap 0 | `0x01` | **Panel Replay supported** (sel-update=0, early-tp=0) |
| `0x000B1` PR cap 1 | `0xa0` | link-off after AS SDP=1, SU Y-gran ext=1 |
| `0x000B2-0x000B4` | `ff ff 04` | SU X gran 0xffff, Y gran 4 |
| `0x001B0`/`0x001B1`/`0x0011A` PR cfg | `00` | PR disabled |
| `0x02022` PR status | `0x20` | state 0 (inactive), frame-lock valid bit set |
| `0x0002E` ALPM caps | `0x05` | AUX-less ALPM supported (no FW standby, no PHY sleep) |
| `0x00116` ALPM config | `0x00` | ALPM disabled |
| `0x00703` eDP cap2 | `0x54` | **panel luminance control cap = 1** |
| `0x00721` backlight mode | `0x04` | bit7=0 ⇒ **not** in luminance-control mode (matches daemon log) |
| `0x00734-0x00736` | `64 38 01` | target luminance 0x013864 = 79,972 mcd/m² (~80 nits) |
| `0x00600` SET_POWER | `0x01` | D0 |
| `0x00107` downspread | `0x10` | AS SDP in PR=0, MSA timing par ignored=0 |
| `0x02004` ESI1 | `0x00` | no PR error |
| `0x02020`/`0x02024` | `00` | no PR error/debug |

⇒ Static gap is now confirmed: the panel supports PSR2/PR/ALPM and the open DP library implements
them, but NVKMS never calls the enable APIs. Next real experiment needs a kernel-side hook
(NVKMS call to `setPanelReplayConfig`/`updatePsrLinkState` or `setAlpmConfig`) plus battery measurement.

### §27 implementation addendum — 2026-12-22 (offline, no hardware touched)

Drafted and locally compile-checked an opt-in PSR / Panel Replay path:

- **`nixos-on-arm` `packages/surface-ultra/nvidia-patches/0015-edp-psr-panel-replay.patch`**
  (wired into `nvidia-n1x.nix` `patchesOpen`; both module params default `false`):
  - `nvidia-modeset` module params `enable_panel_replay` and `enable_psr`
    (`nvkms_enable_panel_replay()` / `nvkms_enable_psr()` in
    `kernel-open/nvidia-modeset/nvidia-modeset-linux.c`).
  - `nvdp-connector.cpp`: `nvDPConfigurePsrPr()` + `nvDPEnablePsrPr()` /
    `nvDPDisablePsrPr()` / `nvDPIsPanelReplaySupported()` / `nvDPIsPsrSupported()`.
    Enables Panel Replay via `DeviceImpl::setPanelReplayConfig` (CRC/error-HPD bits +
    selective-update / early-transport when the sink advertises them) or PSR via
    `ConnectorImpl::updatePsrConfiguration` (PSR2 + HPD-on-CRC when `psrVersion >= 2`),
    gated on `nvConnectorIsInternal` and an actual head attach; disables on detach and
    DPMS-off. Panel Replay enable refuses to proceed unless the active link has FEC
    enabled (`LinkConfiguration::bEnableFEC`), per DP 2.0 §2.17.6.
  - `nvdp-device.cpp`: `nvDPDeviceSetPowerState()` disables PR/PSR before DPCD D3 and
    re-enables after D0.
  - `nvkms-evo.c` / `nvkms-evo4.c`: VSC SDP switches to rev 6 (`STEREO_PR`, 16 valid
    bytes) with `PR_STATE=1`, `SU_COORDINATES_VALID=1` and full-panel SU X/width/Y/height
    when PR is active (or sets `psrState`/`psrUpdateRfb` for PSR), and programs
    `HEAD_SET_VSC_SDP_CTRL` mode `PANEL_REPLAY` / `PSR1` plus
    `HEAD_SET_DISPLAY_RATE = ONE_SHOT_SELF_REFRESH` and `SELF_REFRESH=ENABLE`.
  - **Built**: `nix build --override-input nixos-on-arm path:~/development/nixos-on-arm
    .#nixosConfigurations.surface-ultra.config.system.build.toplevel` succeeded
    (`/nix/store/iqb2kbk6v8vs64dbwq851zdywnnjkh1x-nixos-system-surface-ultra-26.05.20261220.9412c28`)
    against the current local `nixos-on-arm` tree (includes the concurrent 0049 pwrap patch).
    The nvidia-open 620.85.02 modules rebuilt with 0015
    (`/nix/store/h3frdj6aalzfl2wq8pa5l4vc8cvdi6ma-nvidia-open-620.85.02-7.3.8`), and
    `modinfo` on `nvidia-modeset.ko.xz` in that toplevel shows
    `enable_panel_replay` / `enable_psr`. Kernel 7.3.8 rebuilt with the current
    patchset (`/nix/store/7593bfnv4gssw4h0lx9q37n1vfmy98pl-linux-7.3.8`), and the
    running system was not switched.
  - **Not yet loaded or measured**; test with
    `nvidia_modeset.enable_panel_replay=1` or `nvidia_modeset.enable_psr=1`
    (or `options nvidia_modeset enable_panel_replay=1`) on battery.
- **`nvdriver`**: added `src/nvidia/src/gpu/dp_psr.rs` (`gpu::dp_psr`) with the same
  DPCD register definitions (`0x70/0x71`, `0xB0/0xB1`, `0x2E`, `0x170`, `0x1B0/0x1B1/0x11A`,
  `0x116`) plus cap parsing, config encoders, AUX read/write helpers over `dp_aux`, and a
  `PsrPolicy`/`choose_action` gate (Panel Replay preferred only when FEC is on, else
  PSR, else none); 5 unit tests pass, `cargo fmt` clean. Not wired into a policy caller yet.
  Kernel modules built against the patched 7.3.8 kernel tree with
  `ARCH=arm64 KERNEL_SOURCES=... KERNEL_OUTPUT=... make modules`:
  `nvidia_rs.ko`, `nvidia_rs_modeset.ko`, `nvidia_rs_drm.ko`, `nvidia_rs_peermem.ko`.
  The post-build `tools/check_kernel_module.py` gate fails only on the pre-existing
  arm64 `no_Rust_object_calls_to_memcpy_memset_memmove` check (reproduced identically
  on a pristine HEAD worktree; `dp_psr` is not linked into the kernel object).

### §27 repin + boot-menu test entries — 2026-12-23

- **`nixos-on-arm` `0160915`** (pushed to `main`, locked in dotfiles `flake.lock`):
  - omarchy-pkgs re-pinned `c43e20d` -> `1708538` (2026-12-23): 0003-0011 unchanged,
    added 0012 (DSC RC tables), 0013 (Bigscreen Beyond WAR), 0014 (RMAPI DMA mapping),
    0015 (sync_file NULL), 0016 (vmalloc fallback for atomic state). The teo-casares
    combined RTD3 patch was renamed `patchTeoSurfaceUltra` (was misnamed `patch0012`).
  - ikegam/surface-ultra-misc re-pinned `48f0529` -> `f8fc1d0` (2026-12-21): wake-timer
    s2idle guard (`guard_fires`/`last_cycles`), sdw-frame, speaker-amp regcache/SDCA.
  - New `nvidia-patches/0016-nvpcf-3x-dsm-buffer.patch` (NVIDIA#1521): caps NVPCF 3.x
    `_DSM` Arg3 at 1 KiB and drops the `/4` on the receive buffer.
  - `nvmeSuspendQuirk` default corrected to the host's `15b7:5050` (host still nulls it;
    0034 DMI quirk covers the machine).
- **dotfiles host**: `services.earlyoom.enable = true` (unified-memory CUDA allocations are
  not cgroup-accounted); added boot-menu specialisations `panel-replay` and `psr` that set
  `nvidia_modeset.enable_panel_replay=1` / `nvidia_modeset.enable_psr=1`.
- **Built**: locked toplevel `/nix/store/1rxfapbn3miq4dcnvwvqbrsnxd3wrz06-nixos-system-surface-ultra-26.05.20261220.9412c28`
  with kernel `/nix/store/aj26izgm4kh19vcd2av129vmgi6f0p5h-linux-7.3.8` and nvidia-open
  `/nix/store/84cbnyiccx2g1w5xdnjaqmyfiv123kys-nvidia-open-620.85.02-7.3.8` (0012-0016
  applied; `enable_panel_replay` / `enable_psr` present).
- **Still open**: 0046 (omarchy 1105 dynamic USB4 root-port PM) remains disabled pending a
  newer `nhi_platform.c` base; `earlyoom` service present in toplevel.

## §28 Sub-10 W awake idle (`0015` Panel Replay), Windows baselines, `0x12FF00`, and wake timing (2026-12-23)

- **Windows baselines captured (`docs/sleep-capture-20261223/`):**
  - Modern Standby (`sleepstudy-20261223-212847`, 38.0 min, unplugged): **`0.331 W`** (`210 mWh`, SW DRIPS `99.15%`, HW DRIPS `98.23%`, platform wake latency **`14 ms`**, eDP panel power-on `744 ms`, total `764 ms`).
  - Empirical awake idle (core OS only, `2%` CPU, `bri=1`, services killed): **`5.84 W` min / `6.15–6.89 W` avg**.
- **`0015` eDP Panel Replay (`nvidia_modeset.enable_panel_replay=1`) — sub-10 W breakthrough:**
  - `dmesg` confirms engagement: `nvidia-modeset: GPU:0: DP: enabled Panel Replay on internal panel`.
  - Active chat (`power-saver`, `bri=1`, 20 s `energy_now`): **`12.60 W` avg** (`power_now = 12.71 W`, GPU `P8 1.26 W`), down from `14.0–16.6 W`.
  - Clean idle (`power-saver`, `bri=1`, `2%` CPU, `338 MHz – 2.0 GHz`, `45 °C`, `btop` 2 s redraw): **`9.92 W`** (`07:56` remaining at `79%` ≈ **10 h** on a full charge!) — **`−10 W`** from the original `19–20 W` Linux baseline, now **`~3.0–4.0 W`** above Windows' stripped core-OS floor.
  - Promoted `nvidia_modeset.enable_panel_replay=1` to default `boot.kernelParams` in `systems/aarch64-linux/surface-ultra/default.nix` and removed the `panel-replay` / `psr` debug boot-menu specialisations.
- **Raw physical `0x12FC00` & `0x12FF00` check (`n1x_scpsys_dbg base=0x12F000`):**
  - `0x12FC00` (`DVFSRC`) = `0x00000001` (already set by `0019`).
  - `0x12FF00` (`CpuIdle\SuspendMode`) = `0x00000000` (Windows `nvpep.sys` writes `0x004F5349` `"OSI"`). Live write persisted across sleep, proving firmware actively reads it — but caused `Timekeeping suspended for 0.000 seconds` × 96 because Linux's ACPI `processor_idle` still runs PSCI `PC` mode rather than `OSI` mode. Reverted to `0x0`; switching Linux PSCI idle to `OSI` remains the #1 `s2idle` lead (`0.68 W → 0.331 W`).
- **Linux `s2idle` resume timing breakdown (`pm_print_times=1`):**
  - `noirq resume` (`643.30 ms` total) is **100%** `pcieport 000f:00:00.0` (`152.93 ms`) + `nvidia 000f:01:00.0` (`488.89 ms`).
  - `resume` (`438.58 ms` total) is dominated by `nvidia 000f:01:00.0` (`380.26 ms`).
  - Total GPU + root-port resume time: **`1,022 ms`** (vs **`14 ms`** platform exit on Windows). Everything else finishes in parallel inside `nvidia`'s shadow.

## §29 `Standby-DRIPS` live counters & PSCI `OSI` experiment (`0051`, 2026-12-24)

- **Baseline `PC` mode counters (`0x12F160..0x12F1A8`, after one `0.788 s` `s2idle`):**
  - `CLU0-DSUOFF` (`0x12F168`): `7,779`
  - `CLU1-DSUOFF` (`0x12F178`): `23,241`
  - `PGKSL` (`0x12F188`): `0`
  - `PGKLL` (`0x12F198`): `990`
  - **`DRIPS` (`0x12F1A0` / `0x12F1A8`):** `0x2eda1c90` (`786 ms / 788 ms = 99.7%`), count `1` (`cpu0 LPI-6 s2idle_usage=1`).
  - Confirms Linux *does* enter hardware `Standby-DRIPS` (`0x020100F0`) in `PC` mode.
- **Test of `psci_set_osi_mode(true)` + `0x12FF00 = 0x004F5349 ("OSI")` (`0051`, opt-in `power_wrap_drv.psci_osi=1`):**
  - Boot succeeded cleanly: `mtk_pwrap NVDA6210:00: PSCI OSI: enabled (psci_set_osi_mode=0, 0x12ff00=0x4f5349)`.
  - On `s2idle`, `Timekeeping suspended for 0.000 seconds` fired and **all** cluster/package/DRIPS counters stayed `0` (`CLU0=0`, `CLU1=0`, `PGKSL=0`, `PGKLL=0`, `DRIPS=0`); `noirq resume` dropped `642 → 391 ms` only because the SoC never powered down.
  - **Root cause:** Linux's flat `drivers/acpi/processor_idle.c` has no hierarchical last-man-standing `genpd` state coordination (unlike `cpuidle-psci-domain.c` on DT), so TF-A rejects every `CLU`/`PKG`/`DRIPS` transition when `OSI` mode is active.
  - **Next step:** `0051` left `enable = false` in `slu-patches.nix` and temporary `specialisation.psci-osi` removed; true `OSI` mode on Linux requires hierarchical ACPI-to-`genpd` PSCI domain coordination.

### Next Up (ordered)
1. **`nvidia 000f:01:00.0` resume latency** (`869 ms` GPU + `153 ms` root port = `1,022 ms` vs `14 ms` platform exit on Windows).
2. **Last two `CTRL_BY_SCMI` D3 devices** (`enable=1, device_state=3`): `\_SB_.ASD0` (`NVDA9022:00`, `mt8901-audio`, `dev_id=0x1c`) and `\_SB_.COM3` (`NVDA0240:01`, `mt6577-uart` / `serial0`, `dev_id=0x2a` — verify lid-wake carefully).
3. **Hierarchical ACPI-to-`genpd` PSCI `OSI` coordination** so `psci_set_osi_mode(true)` + `0x12FF00 = "OSI"` actually work with `CLU`/`PKG`/`DRIPS` (targets the remaining `0.68 W → 0.331 W` `s2idle` gap).

## §30 `0052` fix: `rp_com_idle_d0=0` resolves overnight `status=Full` suspend crashes (2026-12-25)

- **Pattern (2/2 crashes before `0052`):**
  - `2026-12-23T15:29:58` (`0049`, `status=Full`): hung/reset inside `s2idle` entry.
  - `2026-12-24T08:11:04` (`0050`, `status=Full`): woke from 8 h `n1x_wake_timer` with a `mac80211` `ieee80211_rx_list` `WARNING` on `mt7925e` (`\_SB_.PCI9.RP0_`), then hung/reset on re-suspend 40 s later.
- **Overnight A/B test with `0052` (`rp_com_idle=Y`, `rp_com_idle_d0=N`):**
  - `2026-12-25T00:27:15 → 08:27:26` (**8.00 h**, `status=Full`): woke cleanly on `n1x_wake_timer` wake #1.
  - `2026-12-25T08:28:07 → 09:06:14` (**38 min**, `status=Full`): re-suspended cleanly and woke on lid open (`irq=137`).
  - **0** `mac80211` warnings, Wi-Fi `wlP9p1s0` `UP, LOWER_UP`.
- **Action:** flipped `rp_com_idle_d0` default to **`false`** in `0052-pci-mtk-pwrap-com-idle-param.patch` (keeps `SCMI_COM_IDLE` enabled for `PCI6.RP0_` SD in `D3cold`, skips `PCI9.RP0_` Wi-Fi in `D0` by default while preserving the live `0644` sysfs toggle).
- **Separate observation:** `NVRM: Xid (PCI:000f:01:00): 56, CMDre 00000000 00003c48 000439a8 00000004 00800000` fires once on boot and once on each resume (non-fatal; likely from Panel Replay modeset).

## §31 Third silent `s2idle` hard-reset (`boot -2`) & wedged GPU/GSP post-reset (`boot -1`) (2026-12-26)

- **Crash (`boot -2`, `rp_com_idle=Y`, `rp_com_idle_d0=N`):**
  - Completed **8 consecutive clean `s2idle` cycles** (including two 8 h overnight sleeps and a 6 h 06 m sleep `09:37 → 15:43`).
  - On sleep #9 (`2026-12-26T16:19:13`, **`status=Discharging`, `63.60 Wh` / 66.5%**), logged `PM: suspend entry (s2idle)` and `Filesystems sync: 0.139 seconds`, then **zero** bytes until reset ~4 h 47 m later (`21:06`).
  - **No pstore entry** (latest pstore is `Dec 21 11:44`) → hardware/SoC watchdog reset, not a normal Linux Oops.
  - **Falsifies both `status=Full`/AC and `PCI9.RP0_` (Wi-Fi in D0) as the sole cause.**
- **Correlation matrix across all 3 silent `s2idle` resets (0 resets in all 13 sleeps before `0049`):**
  - `2026-12-23T15:29:58` (`Full`, `98.51 Wh`): `0049=ON` (`PCI6` + `PCI9`), `0050=off`, `0052=off`, `0015 Panel Replay=off`.
  - `2026-12-24T08:11:04` (`Full`, `96.37 Wh`): `0049=ON` (`PCI6` + `PCI9`), `0050=ON`, `0052=off`, `0015 Panel Replay=ON`.
  - `2026-12-26T16:19:13` (`Discharging`, `63.60 Wh`): `0049=ON` (`PCI6` only), `0050=ON`, `0052=ON`, `0015 Panel Replay=ON`.
  - **`0049` (`PCI6.RP0_` SD `SCMI_COM_IDLE`)** is the only change present on all 3 crashes and absent on all 13 prior clean sleeps.
- **Why the post-crash reboot (`boot -1`) was broken until a clean reboot (`boot 0`):**
  - The watchdog/warm reset left GB20B (`000f:01:00.0`) GSP/FWSEC wedged:
    - `NVRM: GPU0 GspStatusQueueInit: msgqRxLink failed: -12, nvStatus 0x00000065`
    - `NVRM: GPU0 ksec2PrepareBootCommands_GB20B: FWSEC timed out processing COT command`
    - `NVRM: GPU 000f:01:00.0: RmInitAdapter failed! (0x62:0x65:2208)`
  - GNOME Shell fell back to `simpledrm` (`/dev/dri/card0`, software rendering) → wrong scaling, broken loading, apps failing to launch.
  - A clean reboot (`boot 0`) cleanly re-initialized GPU/FWSEC.
- **`NVRM: Xid 56` correlation:**
  - `NVRM: Xid (PCI:000f:01:00): 56, CMDre 00000000 00003c48 000439a8 00000004 00800000` (Display Engine exception) fires on the **exact second** of every `nvidia-modeset: GPU:0: DP: enabled Panel Replay on internal panel` (Panel Replay is disabled 3 s before `s2idle` entry).
- **A/B test applied:**
  - Set `power_wrap_drv.rp_com_idle=0` in `systems/aarch64-linux/surface-ultra/default.nix` (`boot.kernelParams`) to completely disable `0049` (`PCI6.RP0_`) while keeping `0050` and Panel Replay enabled.

## §32 Fourth silent `s2idle` freeze (`boot -1`, `rp_com_idle=N`) — `0049` ruled out (2026-12-27)

- **Crash (`boot -1`, `rp_com_idle=N`, `rp_com_idle_d0=N`):**
  - Entered sleep at `2026-12-26T21:48:38` (`status=Not charging`, `77.88 Wh` / 80%).
  - Zero logs after `Performing sleep operation 'suspend'...`; **no pstore entry** (latest still `Dec 21 11:44`).
  - `energy_now` next morning (`08:52`): **`77.97 Wh` (80%)** — no overnight drain.
  - **Key symptom:** opening the lid did **NOT** wake or reboot the machine; user had to **hit the power button**, triggering a fresh boot at `08:49:55`. Neither `n1x_wake_timer` (8 h mark at `05:48`) nor the lid sensor woke it → **dead/frozen in `s2idle`**, not a spontaneous reboot during sleep.
  - `boot 0` came up clean (no `GspStatusQueueInit` / `FWSEC` error this time).
- **Eliminated as sole cause across all 4 freezes:**
  - `0049` (`rp_com_idle`) — froze on #4 with `rp_com_idle=N`.
  - `0052` (`rp_com_idle_d0`) — froze on #1–#2 before `0052`.
  - `0050` (`PCIB/C/D.RP0_` D3) — froze on #1 before `0050`.
  - `0015` (Panel Replay) — froze on #1 before `0015`.
  - `status=Full` / AC — froze on #3 while `Discharging` at 66.5%.
- **Remaining suspects (all landed `2026-12-22`, right before the 4 freezes started):**
  1. `0048` (`PSHI`/`PSLI` bits `[3:1]` lowered from `4` to `0`/`2` — directly alters GPU/SoC perf registers `0x051CC4DC` and `0x1C871E00`).
  2. `ee2d277` (`cpuidle.governor=teo` + `HZ_100`).
  3. Intermittent `n1x_wake_timer` / `s2idle` / `nvidia 000f:01:00.0` firmware hang.
- **Confirmed upstream root match (2026-12-27):**
  - `omacom/omarchy-pkgs#5964` (`linux-omarchy-aarch64: allow opting out of N1x DRIPS during suspend`) reports the **exact** same Surface Laptop Ultra symptom: journal ends at `PM: suspend entry (s2idle)`, next boot hits `GspStatusQueueInit: msgqRxLink failed: -12` → `simpledrm` fallback → clean reboot recovers.
  - `ikegam/surface-ultra-misc/tree/main/wake-timer` confirms the same ~9–10 h N1X `DRIPS` reset across Surface Laptop Ultra, ProArt P16 (`#1958`), and Lenovo Yoga 9 16N1X11 (`amurgola/yoga-9-16n1x11-linux`). Root cause still unknown upstream; `sapd-lps0`, `osi-idle`, lid hook, and NVIDIA driver version made no difference.
- **Fix/mitigation applied:**
  - Reverted `cpuidle.governor=menu` → `cpuidle.governor=teo` and dropped `power_wrap_drv.rp_com_idle=0`.
  - Lowered `wakeTimerPeriod` from `28800` (8 h, right on the cliff) to **`7200` (2 h)** matching `ikegam`'s verified default (19.3 h / 9 consecutive cycles).





