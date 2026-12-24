# Surface Laptop Ultra — Windows SleepStudy & `nvpep.sys` Analysis (2026-12-23)

## 1. SleepStudy Baseline (`sleepstudy-20261223-212847.{html,xml}`)

- **Session:** `2026-12-23 21:30:17` local (`2026-12-24T03:30:17Z`), unplugged (`Ac=0`), `DisconnectedStandby=1`
- **Duration:** `2279.57 s` (**38.0 min**)
- **Enter / Exit:** `0x101 (Transition To Sleep)` → `0xf (Lid)`
- **Battery Drain:** `88,120 mWh → 87,910 mWh` = **`210 mWh` / `331 mW` (0.331 W)**
  - Best Windows measurement so far (previous record: `0.356 W` over 23.6 min).
  - Current Linux `s2idle` raw record: `0.68 W` (`~0.35 W` remaining gap).
- **DRIPS Residency:**
  - SW DRIPS (`LowPowerStateTime`): `2260.19 s` (**99.15%**)
  - HW DRIPS (`HwLowPowerStateTime`): `2239.21 s` (**98.23%**)
- **Wake Latency Breakdown (`CsExitLatencyInMs = 764 ms`):**
  - `CsExitTimeSpentInResiliency`: `9 ms`
  - `CsExitTimeSpentInPlm`: `4 ms`
  - `CsExitTimeSpentInDam`: `1 ms`
  - `MonitorPowerOnTime`: `744 ms`
  - `ScreenOnOverhead`: `6 ms`
  - The platform/resiliency exit itself is only **~14 ms**; nearly all of the 764 ms is eDP panel power-on.
- **Top Blockers (all negligible):**
  - `MediaTek Wi-Fi 7 MT7925 (\_SB.PCI9.RP0.WLAN)`: `6.00 s` (`[WIFICX]OS Wi-Fi Jobs Waked Up Device`)
  - `USB Root Hub (USB 3.0) (\_SB.USB5.RHUB)`: `5.74 s`
  - `DefaultTask` / `DefaultSubtask`: `1.03 s`

## 2. ETW Trace Notes (`C:\slu-sleep-capture\pep-sleep-20261223-212847.{etl,csv}`)

Not committed to git (65 MB `.etl` / 157 MB `.csv`, left on `C:\slu-sleep-capture\`).
CSV event breakdown (403,192 lines):
- `400,797` `Microsoft-Windows-Kernel-Power` (mostly Event IDs `312`, `314`, `557`, `604`)
- `2,388` `Microsoft-Windows-PDC`
- `4` `nvadsp`
- `0` `nvpep` / `0` `Microsoft-Windows-Kernel-Pep`

Why `nvpep` was absent: it uses a WPP recorder GUID (`WppRecorder_TraceGuid = {6b779a1b-edad-4193-8b07-d15de11f43f6}`) that is not listed by `logman query providers` (and decoding WPP requires TMF/PDB format info anyway).

## 3. Static Decompilation of `nvpep.sys` (Ghidra 12.1.4)

- **File:** `nvpep.sys` (`DriverVer = 10/21/2026,2.30.0.0`, 475,368 B, ARM64 PE)
- **SHA-256:** `94422848bd85f889465b8c17b356dfb30e8bea19c694333d4400d6a6a4ccd500`
- **Local copy (gitignored):** `vendor/nvpep/nvpep.{sys,inf,cat}`
- **PDB path string:** `C:\dvs\git\dirty\host-32bit\3rdparty\jade\src\windows\drivers\power\pep\dmf\ARM64\Release\nvpep.pdb`
- **Overview:** 1,227 procedures, 453 defined strings.

### 3.1 Correction to `surface-ultra-gpu-rail-findings.md` §13.3: `0x12FF00` & `0x12FC00` are **raw physical addresses**

Previously, §13.3 tried adding `0x12FF00` / `0x12FC00` to `SSPM` (`0x1C8B0000`) and `SCPSYS` (`0x1C87B000`) and got `Physical memory read failed`.

In `FUN_140027c60` (called during init), `nvpep.sys` reads `Offset`, `Length`, and `Value` from the registry and passes **`Offset` directly (zero-extended, no base added)** to `MmMapIoSpaceEx(PhysicalAddress, NumberOfBytes, 0x204)` (`PAGE_READWRITE | PAGE_NOCACHE`), executes `dsb SY`, and writes the 32-bit value:

```asm
; CpuIdle\SuspendMode (only written if Value == 0x004F5349, i.e. "OSI")
; 0x140027f6c:
ldr w0, [x29, #0x20]   ; PhysicalAddress = 0x12FF00
ldr w1, [x29, #0x28]   ; NumberOfBytes   = 0x4
mov w2, #0x204         ; PAGE_READWRITE | PAGE_NOCACHE
blr MmMapIoSpaceEx
...
dsb SY
str w9, [x8]           ; *(volatile u32 *)mapped = 0x004F5349 ("OSI")

; DVFSRC
; 0x1400280e0:
ldr w0, [x29, #0x30]   ; PhysicalAddress = 0x12FC00
ldr w1, [x29, #0x38]   ; NumberOfBytes   = 0x4
mov w2, #0x204         ; PAGE_READWRITE | PAGE_NOCACHE
blr MmMapIoSpaceEx
...
dsb SY
str w9, [x8]           ; *(volatile u32 *)mapped = 0x1
```

**Action for Linux:** Inspect `/proc/iomem` (and UEFI/reserved-memory) around `0x12FC00`–`0x12FFFF` on native Linux. Check whether `0x12FC00` is `1` and `0x12FF00` is `0x004F5349` (`"OSI"`) after boot, or if they're uninitialized (`0`) on Linux without `nvpep.sys`! (Only read safely first — confirm what firmware owns that page before writing.)

### 3.2 SCMI Tinysys Protocol (`DMF_Scmi_Tinysys_Common_{Set,Get}`)

`nvpep.sys` routes device/component power-state notifications through an SCMI Tinysys mailbox using two messages:

- **`DMF_Scmi_Tinysys_Common_Set` (`FUN_1400470c0`, wrapper `FUN_140017fc0`):**
  - Header: `0x20003` (message ID `0x03`, protocol `0x20`? — matches §13.4 SSPM records showing `+0x18=0x00020003`)
  - Payload: `0x2000000001` followed by 6 × `u32` args (`param_2..param_7`).
  - Only **6 call sites** exist in the whole driver:
    1. `FUN_140020ff0` — device register / init (followed by `Common_Get` reading back 3 × `u32`)
    2. `FUN_140021530` — device unregister / teardown (uses table offsets `+0x64..+0x70`)
    3. `FUN_140021cd0` — device D-state transition (packs `((param_1+0x8 & 0xff) << 8 | *(u8*)(param_1+0xc)) << 8 | *(u8*)(param_1+0xd)` OR'd with `entry+0x34`)
    4. `FUN_1400220c8` — device notification for GUID **`e3b43f54-2e2d-43ae-b348-f2d3a5fc6700`** (16-byte buffer OR'd with `entry+0x54..0x60`)
    5. `FUN_1400225c8` — component F-state change (packs `((fstate & 0xff) << 8 | (comp & 0xff)) << 8 | flag` OR'd with `entry+0x44`)
    6. `FUN_14002c7f8` — one-shot global `Common_Set` called from `FUN_1400748f0` right after `PoRegisterPowerSettingCallback` on `GUID_ACDC_POWER_SOURCE` (`5d3e9a59-e9d5-4b00-a6bd-ff34ff516548`)
- **`DMF_Scmi_Tinysys_Common_Get` (`FUN_140047748`, wrapper `FUN_140018298`):**
  - Header: `0x20004`
  - Payload: `0x1000000001` + 2 × `u32` args (`param_2`, `param_3`), returns 3 × `u32` values.

### 3.3 Device Table Whitelist for Wake/D-state (`FUN_140020c88`)

`nvpep.sys` checks a hardcoded 14-entry ACPI whitelist when `lVar3+0x260 != 0` and a device requests a wake-capable low-power transition (`FUN_140021cd0`):

- `\_SB.UBF0`, `\_SB.UBF1`, `\_SB.UBF2`, `\_SB.UBF3`
- `\_SB.USB0`, `\_SB.USB1`, `\_SB.USB2`, `\_SB.USB3`, `\_SB.USB4`, `\_SB.USB5`
- `\_SB.PCIB.RP0`, `\_SB.PCIC.RP0`, `\_SB.PCID.RP0`, `\_SB.PCIE.RP0`

### 3.4 Platform Sleep States (PPS0–PPS9, `FUN_140014fc8`)

Debug formatter reads register offset `0x10` via `FUN_140019488(0x10)` (`ShallowPps = val & 0xf`, `ShallowPpsEnable = (val >> 8) & 1`) and enumerates:

| State | Name |
|---|---|
| `PPS0` | `MCUSYS-off` |
| `PPS1` | `DRAM-allow-SR` |
| `PPS2` | `DRAM-SR` |
| `PPS3` | `DRAMC-EMI-off` |
| `PPS4` | `CMN-off` |
| `PPS5` | `BUSPLL-off` |
| `PPS6` | `INFRA-off` |
| `PPS7` | `26M-XTAL-off` |
| `PPS8` | `VCORE-off` |
| `PPS9` | `Allow-VCORE-off-26M-XTAL-on` |

## 4. Next Steps on Linux

1. **Check physical addresses `0x12FC00` (`DVFSRC`) and `0x12FF00` (`CpuIdle\SuspendMode = "OSI"`):**
   - Check `/proc/iomem` / `reserved-memory` first to see what owns that low physical page.
   - Read their current values on Linux (confirm whether firmware leaves them at `0` vs `1` / `0x004F5349`).
   - If `0x12FC00` is `0` on Linux, enabling `DVFSRC` (`1`) is a prime candidate for part of the remaining **`~0.35 W`** `s2idle` gap (`0.68 W` → `0.331 W`).
2. **Wake speed (`~14 ms` platform exit on Windows):**
   - Re-test `0037` (`PS4 + D3hot`) against the new `0.68 W` baseline to skip the `CC.EN=0` full NVMe controller re-init on resume.
   - Measure the `panel-replay` / `psr` boot-menu specialisations (`0015-edp-psr-panel-replay.patch`) for both idle draw and eDP wake latency.
3. **Commit `docs/sleep-capture-20261223/`** before switching back to Linux (do **not** commit `vendor/nvpep/` or the raw `.etl`/`.csv`).
