# Surface Laptop Ultra — `s2idle` / NVMe Windows Verification Prompt

## Current Linux Findings (2026-12-16)
- **Hardware:** Surface Laptop Ultra (NVIDIA N1x / GB10), `0002:00:00.0` (`10de:22ce` Gen5 root port) ↔ `0002:01:00.0` (`15b7:5050` Sandisk `WD_BLACK SN8100 4TB`).
- **Ruled out:** `LPI-6` (DRIPS), `n1x_sapd_lps0`, USB/YubiKey, `mt7925e`, `thunderbolt_platform`, `n1x_wake_timer` — the `~0.526s` no-Linux-IRQ `timekeeping_freeze` bounce (~15–20 W hot sleep) persists with all of them off/unloaded.
- **PCIe / NVMe deadlock on Linux:**
  - With `pcie_aspm.policy=powersave` (`L1=1, L1.1=0, L1.2=0`), `s2idle` resumes reliably but bounces every `0.526s`.
  - With `PCI-PM L1.1` or `PCI-PM L1.2` enabled on `0002:01:00.0`, `s2idle` hangs.
  - Both `0002:00:00.0` and `0002:01:00.0` advertise `DevCap2: LTR+`, `L1SubCap: PCI-PM_L1.2+ PCI-PM_L1.1+ ASPM_L1.2+ ASPM_L1.1+`, **but Linux reads `DevCtl2: LTR-`** (and `0002:00:00.0` has `T_CommonMode=80us`, `0002:01:00.0` has `T_CommonMode=0us`, `LTR1.2_Threshold=166912ns`).
  - `0034-nvme-pci-slu-simple-suspend.patch` (`NVME_QUIRK_SIMPLE_SUSPEND`) is active (`nvme0` recreates queues on resume), yet the `0.526s` bounce still occurs.

---

## Prompt for Windows Session

> We are debugging Linux `s2idle` on this Surface Laptop Ultra with a `Sandisk WD_BLACK SN8100 4TB` (`15b7:5050`) NVMe SSD on `PCIe 0002:00:00.0` (`10de:22ce`). On Linux, `s2idle` bounces every `0.526s` with `L1.1/L1.2` off, and hangs if `PCI-PM L1.1` or `L1.2` is enabled (Linux also has `DevCtl2: LTR-` on both root port and SSD).
>
> Please inspect how **Windows Modern Standby** actually configures this drive and root port:
> 1. Run `powercfg /sleepstudy` (and/or `powercfg /a`) in an elevated prompt to confirm Modern Standby (`S0 Low Power Idle`) works cleanly with low drain and check what D-state / PEP constraint `\_SB.PCI2.RP0.NVME` uses (does Windows use `D3hot` or `D3cold` / `_PR3` / `StorageD3Enable`?).
> 2. Read the PCIe config space / Device Manager / RWEverything / `devcon` / PowerShell details for the `15b7:5050` NVMe SSD and its `10de:22ce` root port:
>    - `DevCtl2` (`LTR` enabled?), `LnkCtl` (`ASPM`, `ClockPM`), `L1SubCtl1` (`PCI-PM L1.1/L1.2`, `ASPM L1.1/L1.2`, `T_CommonMode`, `LTR1.2_Threshold`), and `L1SubCtl2` (`T_PwrOn`).
>    - Whether Windows keeps the NVMe controller in `PS4` (`D0`/`D3hot`) or shuts it down, and whether `APST` / `D3hot` + `L1.2` is used.
> 3. Save/note the exact register values and `sleepstudy` findings so we can mirror them in Linux (`0031-pci-n1x-nvme-l1ss.patch` / `0034-nvme-pci-slu-simple-suspend.patch`).

---

## Windows Findings (2026-12-16)

### 1. Modern Standby & `sleepstudy`
- **`powercfg /a`:** `Standby (S0 Low Power Idle) Network Connected` is active (S1/S2/S3 disabled).
- **`Microsoft-Windows-Kernel-Power` (System Event Log, IDs `506`/`507`):** Clean Modern Standby entries/exits on `Lid` and `Idle Timeout` (e.g., 21-min sleep on `2026-12-08 09:44:25` → `10:05:29`).
- **`powercfg /sleepstudy` (`C:\Users\KyleP\sleepstudy.html`, `Session 30`):**
  - `2026-12-16 10:47:54` → `10:50:17` (**143.15 s**, `EnterReason: Transition To Sleep`, `ExitReason: Lid`, `OnAc: False`).
  - Battery: `92,570 mWh` → `92,490 mWh` (**80 mWh** drained ≈ **2.01 W**, vs 15–20 W hot sleep on Linux).
  - `HasTraceSessionData: False` (2.4-min sleep is below SleepStudy's ~10-min ETW trace threshold, so `FX Devices` / `DRIPS` / `PEP` per-device residency was not attached).

### 2. Active Power Plan & Driver/Registry Configuration
- **Devices:**
  - `PCI\VEN_15B7&DEV_5050&SUBSYS_505015B7&REV_00\4&128A67A&0&0000` (`\_SB.PCI2.RP0.NVME`, `Sandisk Optimus GX Pro 8100 4TB`, FW `830ZRR0A`, `stornvme.sys` `10.0.28000.3779`)
  - `PCI\VEN_10DE&DEV_22CE&SUBSYS_00000000&REV_01\3&36CB97A3&0&00` (`\_SB.PCI2.RP0`, `pci.sys` `10.0.28000.3779`)
- **Active Power Plan (`Balanced`, `powercfg /q`):**
  - `SUB_PCIEXPRESS` → `ASPM`: **AC = `2`, DC = `2`** (`Maximum power savings`).
  - `SUB_DISK` → `DISKIDLE`: **AC = `0x1e` (30 s), DC = `0x1e` (30 s)**.
- **PnP Properties (`Get-PnpDeviceProperty`):**
  - Both devices report `DEVPKEY_PciDevice_SupportedLinkSubState = 15` (`0x0F`: PCI-PM L1.1/L1.2 and ASPM L1.1/L1.2 all supported).
  - NVMe reports `DEVPKEY_PciDevice_D3ColdSupport = 258` (`0x102`), `DEVPKEY_PciDevice_S0WakeupSupported = True`, `CurrentLinkSpeed = 5` (Gen5), `CurrentLinkWidth = 4`, `CurrentPayloadSize = 2` (512 B).
  - `DEVPKEY_Device_PowerData`: NVMe `Caps = 0x00000009` (`D0 | D3`), Root Port `Caps = 0x00000099` (`D0 | D3 | WakeFromD0 | WakeFromD3`).
- **Registry (`...\VEN_15B7&DEV_5050...\Device Parameters\e5b3b5ac-9725-4f78-963f-03dfb1d828c7`):**
  - **`ForceSBR = 1`** (Secondary Bus Reset).

### 3. ACPI DSDT (`HKLM:\HARDWARE\ACPI\DSDT`, `\_SB.PCI2.RP0_`)
- **`_PR0` / `_PR2` / `_PR3` / `_PRR`:** All reference `PowerResource (R6RR, 5, 0)`.
  - Note: `R6RR` has `_STA` returning `1` and **empty** `_ON`, `_OFF`, and `_RST` methods in AML (power gating / link reset is handled by `PEPD`/firmware or SBR, not AML GPIOs).
- **`_S0W`:** `4` (`D3cold`).
- **`_DSD` properties:**
  - **`StorageD3Enable = 1`** (GUID `5025030f-842f-4ab4-a561-99a5189762d0`) — instructs Windows `stornvme` + `pci.sys` to transition the NVMe SSD into **`D3cold`** during Modern Standby.
  - **`FundamentalDeviceResetTriggeredOnD3ToD0 = 1`** (GUID `fdf06fad-f744-4451-bb64-ecd792215b10`).
  - **`HotPlugSupportInD3 = 1`** (GUID `6211e2c0-58a3-4af3-90e1-927a4e0c55a4`).
- **`_DSM` (`e5c937d0-3553-4d7a-9117-ea4d19c3434d`):**
  - Function 8 returns `1`.
  - Function 9 (LTR) returns `{ 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0, 0xFFFFFFFF }` (no platform LTR override — OS/driver must enable `DevCtl2.LTR` directly).

### 4. Actionable Linux Implementation Plan (When Switching Back)
1. **Path A — Test `D3cold` / `StorageD3Enable` (mirroring Windows):**
   - Test **without** `NVME_QUIRK_SIMPLE_SUSPEND` (`0034-nvme-pci-slu-simple-suspend.patch` / `nvme.quirks=15b7:5050:simple_suspend`).
   - Verify whether Linux `nvme` + `pcieport` honor `StorageD3Enable = 1` + `_PR3` (`R6RR`) + `_S0W = 4` (`D3cold`) and recover cleanly on resume (matching `FundamentalDeviceResetTriggeredOnD3ToD0 = 1` / `ForceSBR = 1`).
2. **Path B — If staying on `NVME_QUIRK_SIMPLE_SUSPEND` (`D0` / APST `PS4`):**
   - Keeping the NVMe in `D0` (`PS4`) requires **LTR** + **ASPM L1.2** so the PCIe link/SoC PHY can enter L1.2.
   - Fix `DevCtl2: LTR+` on both `0002:00:00.0` (`10de:22ce`) and `0002:01:00.0` (`15b7:5050`) and align L1SS timing (`T_CommonMode` / `LTR1.2_Threshold` / `T_PwrOn`) in `0031-pci-n1x-nvme-l1ss.patch` so L1.2 engages without hanging.

### 5. Remaining Optional Windows Capture (Not Yet Collected)
- **Live PCIe config space registers in Windows D0** (`DevCtl2.LTR`, `LnkCtl`, `L1SubCtl1`, `L1SubCtl2`) — requires a kernel-mode reader (e.g., WinDbg local kernel debug `!pci` or `RWEverything`), none of which are currently installed.
- **≥10-minute `sleepstudy` trace** — only needed if we want `HasTraceSessionData: True` to confirm `\_SB.PCI2.RP0.NVME` 100% `D3cold` / `DRIPS` residency in SleepStudy.

---

## Follow-up Prompt for Windows Session (2026-12-16 Afternoon)

### Updated Linux Findings
- `SSDT3` confirmed `\_SB.PCI2.RP0.NVME` genuinely has `StorageD3Enable = 0` in firmware (`StorageD3Enable = 1` is on `\_SB.PCI6.RP0` SD card reader), and `P2RR._ON/_OFF` are empty in AML (`mtk_pwrap` does not bind `PCI2`).
- `pm_test=platform` passes 100% cleanly with `PCI-PM L1.1` and `PCI-PM L1.2` enabled on `0002:01:00.0` (`WD_BLACK SN8100 4TB`).
- **However, real `s2idle_enter()` wedges hard** (never wakes, `pstore` empty) whenever `PCI-PM L1.1` or `L1.2` is enabled on `0002:01:00.0` in `D3hot` — tested with both `0034` (`CC.EN=0`) and `0037` (`PS4 + D3hot`), and even with `LPI-6` (`state6`) disabled.
- Without `L1.1/L1.2` (`powersave` / `default` with `L1.1=0, L1.2=0`), `s2idle` never crashes but bounces every `0.526s`.

### What We Need from Windows Now
1. **Run a 12–15 minute unplugged Modern Standby sleep** (lid closed, AC unplugged) so `powercfg /sleepstudy` captures `HasTraceSessionData: True`.
2. Record from that `sleepstudy` session:
   - **SW DRIPS %** and **HW DRIPS %**, plus steady-state **mW / W** drain over the 12–15 minutes.
   - Under **`FX Devices` / `Top Offenders`**, what state `\_SB.PCI2.RP0.NVME` (`Sandisk 15b7:5050`) and `\_SB.PCI2.RP0` reached, whether `WD_BLACK SN8100` actually enters HW DRIPS or blocks it (~2 W), and what PEP/blocker entries appear.
3. *(Optional, if available)* Check if `L1SubCtl1` (`PCI-PM L1.1/L1.2` vs `ASPM L1.1/L1.2`) can be read on `10de:22ce` / `15b7:5050` in Windows.

---

## Windows Follow-up Results (2026-12-16 Afternoon)

### 1. 23.6-Minute Unplugged `sleepstudy` (`Session 32`, `docs/sleepstudy-report.html`)
- **Window:** `2026-12-16 14:26:56` → `14:50:32` (**1,416.26 s / 23.6 min**, `EnterReason: Transition To Sleep`, `ExitReason: Lid`, `OnAc: False`, `HasTraceSessionData: True`).
- **Battery Drain:** `97,170 mWh` → `97,030 mWh` (**140 mWh** drained ≈ **0.356 W / 356 mW**).
- **DRIPS Residency:**
  - **SW DRIPS (`SwLowPowerStateTime`):** `1,389.59 s` (**98.1%**)
  - **HW DRIPS (`HwLowPowerStateTime`):** `1,376.67 s` (**97.2%**)
  - **`Surface Subsystem` `EC`:** **98%** (`1,390.15 s`) in `L2`, **2%** (`2.88 s`) `Active`.
- **`FX Devices` / `TopBlockers`:**
  - `\_SB.PCI2.RP0.NVME` (`PCI\VEN_15B7&DEV_5050...`, `stornvme`) and `\_SB.PCI2.RP0` are registered (`RegisteredDevices.60` / `61`) and had **0 blockers / 0% active time** (confirmed the `WD_BLACK SN8100` does not block HW DRIPS on Windows, even with `StorageD3Enable = 0` in `SSDT3`).
  - Only `FX Devices` with any active time were `\_SB.CNT0` (`1.31 s`), `\_SB.PCI9.RP0` / `WLAN` (`1.23 s`), `\_SB.PCI6.RP0` / `RLTK` (`0.39 s`), `\_SB.COM3` / `MSHW0084` (`0.30 s`), and `\_SB.PCIF.RP0` / `IGPU` (`0.11 s`) — all <1%.

### 2. Live PCIe Config Space (`kdARM64.exe -kl` via `MCFG` ECAM)
- **`MCFG` Segment 2 ECAM Base:** `0x000000f320000000` (Bus `0..15`).
- **`0002:00:00.0` (`10de:22ce` Gen5 Root Port, `0xf320000000`):**
  - `PMCSR = 0x0008` (`D0`, `PME_En=0`)
  - `LnkCtl = 0x0042` (**`ASPM=L1`**, `ClkPM=0`), `LnkSta = 0xf045` (`Gen5 x4`)
  - `DevCtl2 = 0x0426` (**`LTR_En=1`** — unlike Linux's `LTR-`)
  - `L1SubCap = 0x00280a1f` (`PCIPM_L1.2+ PCIPM_L1.1+ ASPM_L1.2+ ASPM_L1.1+`, `PortT_CommonMode=10us`)
  - `L1SubCtl1 = 0x0000500f` (**`PCIPM_L1.2=1, PCIPM_L1.1=1, ASPM_L1.2=1, ASPM_L1.1=1`**, **`T_CommonMode=80us`**, **`LTR_L1.2_Threshold=0ns`**)
  - `L1SubCtl2 = 0x00000041` (**`T_PwrOn=80us`** `[val=8, scale=1]`)
- **`0002:01:00.0` (`15b7:5050` NVMe SSD, `0xf320100000`):**
  - Bus 1 ECAM (`0xf320100000`) was not directly readable via `kdARM64 -kl` (`dd /p` / `!kext.dd` returned `????????` / `Physical memory read failed`). `pci.sys` `PciCfg` (`0xffff8784fedfb3a0`) shows `PCIe` cap at `0x70` (`len 0x34`) and `L1SS` cap at `0x238` (`len 0x18`).
- **Key Linux Takeaway:** Windows enables **`DevCtl2.LTR_En=1`**, **`ASPM=L1`**, all 4 L1SS bits (`0x0f`), **`T_CommonMode=80us`**, **`T_PwrOn=80us`**, and **`LTR_L1.2_Threshold=0ns`** on `0002:00:00.0` (`10de:22ce`).

## Linux `s2idle` Resolution & Remaining Power Gap (2026-12-16)
- **Root causes fixed:**
  1. `pcie_aspm.policy=powersave` in `kernelParams` stripped `PCI-PM L1.1/L1.2` from `0002:01:00.0` (`WD_BLACK SN8100`), causing the `0.526s` bounce. Switching to `pcie_aspm.policy=default` + `0031` (`ASPM L1` on `RTS525A`/`MT7925` + `PCI-PM L1.1/L1.2` on NVMe) eliminated all bounces (`Timekeeping suspended for 7200.740s` continuous).
  2. `0020` unmasked EINT `46` (`n1x-power-button`) and `95` (`ACPI:Event` / `LID0`) in `mt8901_eint_event_unmask` so SPM wakes `state5`/`state6` (`Standby-DRIPS`). Without this, `state6` slept cleanly (only `n1x_wake_timer` could wake it) and looked wedged on power button press.
  3. `0038` intercepts `EINT 95` (`pol=0`, lid-open -> lid-close) inside `mtk_eint_irq_handler()` while suspended, flips polarity to `ActiveHigh` (`pol_set`), acks it, and skips `generic_handle_domain_irq()` so `s2idle_loop()` stays asleep with zero screen flash while still waking on lid-open.
- **NVMe suspend options (`0034` vs `0037`, both with `PCI-PM L1.1/L1.2`):**
  - **`0034` (`NVME_QUIRK_SIMPLE_SUSPEND`, active):** Sets `CC.EN=0` (full NVMe controller shutdown) before putting `0002:01:00.0` into `D3hot` + `PCI-PM L1.1/L1.2`. On resume, the kernel re-initializes the NVMe controller from scratch (`reset_work` / queue setup).
    - *Pros:* Lower measured draw (**`1.48 W`** over `4634s` / 77 min), simpler controller state during sleep (controller firmware is off), matches upstream `ikegam` / `nixos-on-arm` approach.
    - *Cons:* Slightly longer NVMe resume (~few hundred ms controller re-init).
  - **`0037` (`PS4 + D3hot`, disabled in `slu-patches.nix`):** Leaves `CC.EN=1` and transitions the drive to NVMe non-operational power state `PS4` before `D3hot` + `PCI-PM L1.1/L1.2` (mirroring Windows `stornvme` behavior).
    - *Pros:* Skips full controller re-init on resume.
    - *Cons:* Slightly higher measured draw (**`1.59 W`** over `1021s` / 17 min) and keeps controller state alive across `s2idle`.
- **Measured `state6` (`Standby-DRIPS`) power:**
  - `state4` (package idle only): `~8.28 W` (`400 mWh / 174s`).
  - `0037` (`PS4 + D3hot` + `n1x_sapd_lps0`): `1.59 W` (`450 mWh / 1021s`).
  - `0034` (`CC.EN=0` simple suspend): **`1.48 W`** (`1900 mWh / 4634s` / 77 min, zero bounces).
  - `0034` with `mt7925e` + `btusb` unloaded: `1.62 W` (`240 mWh / 533s`).
- **Remaining `~1.12 W` gap vs Windows (`1.48 W` vs `0.356 W`):**
  - Ruled out: NVMe (`0034` vs `0037`), Wi-Fi/BT (`mt7925e`/`btusb`), USB root hubs (`usb1..usb8` all `auto suspended`), `pci-mtk-pwrap` D3 (`PCI6`/`PCI9`/`PCIB..D` all enter `mtk_pwrap_dev_suspend`), and duplicate `n1x_sapd_lps0` (`0032` already sends `0x3f8`).
  - **Confirmed root cause (`nvidia-open 620.85.02`):** `/proc/driver/nvidia/gpus/*/power` reports `Tegra iGPU Rail-Gating: Disabled`, `S0ix Power Management: Platform Support: Supported / Status: Disabled`, and `nvidia-smi` shows the GPU idling at **`P8, 0.94 W`** (`000f:01:00.0` in `D0`). Disassembly of `nv-kernel.o_binary` (`rm_init_dynamic_power_management` at `0xcfadc0`, `_nv000682rm` at `0xcfbee0`) + `nvidia/nv.c:5962-5968` confirms:
    1. RM's `S0ix` path (`[x23, #577]`) requires `GC6`/`GCOff` (`[x20, #2916]`), which `GB20B`/`GB10Y` iGPU reports as `Not Supported`.
    2. The `GB10Y` iGPU rail-gating path (`is_tegra_pci_igpu_rg_enabled` in `nv-clk.c:511` / `nv.c:6305`) calls `nv_pci_tegra_pm_init()`, which is **stubbed out to `return NV_FALSE;`** in `nvidia-open 620.85.02` (`nvidia/nv.c:5962-5968`).
    - Until NVIDIA implements `nv_pci_tegra_pm_init` / `GB10Y` iGPU rail-gating (or `nvdriver` / `suspend-then-hibernate`), that `~0.94 W` GPU rail accounts for almost the entire `~1.12 W` gap vs Windows (`1.48 W - 0.94 W = 0.54 W`).
