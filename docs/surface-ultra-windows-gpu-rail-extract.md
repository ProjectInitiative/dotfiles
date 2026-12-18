# Surface Laptop Ultra — Windows GPU-Rail (`10de:2e03`) Extraction Runbook

Use this when booted into Windows (or WSL) to grab the last pieces needed for the
`~1.12 W` `s2idle` GPU-rail gap (see `docs/surface-ultra-gpu-s2idle-roadmap.md`).
Everything below is **read-only** — no installs, no driver changes.

## What we already have (do NOT re-collect)

- **Sleepstudy**: `docs/sleepstudy-report.html` (Session 32, 23.6 min, 140 mWh ≈ **0.356 W**,
  SW DRIPS 98.1% / HW DRIPS 97.2%). It already shows `\_SB.PCIF.RP0/IGPU` registered in
  `FX Devices` with **0.11 s active time (<1%)** → Windows *does* gate the GPU. No new
  sleepstudy run is needed.
- **`nvpep.sys`** (NVIDIA PEP) — extracted from the public Surface MSI; statically analysed
  (`/tmp/slu-gpu-ws/notes/agent-rea-nvpep.md`).
- **`nvlddmkm.sys` 616.00 ARM64 + `nv_surface_woa.inf`** — extracted from NVIDIA's public
  RTX Spark Developer Preview driver. The INF lists `PCI\VEN_10DE&DEV_2E03&SUBSYS_01091414`
  and sets `EnableRuntimePowerManagement=1`, `PCIEPowerControl=0x35`, `R590WOA_*`, and
  deletes `RMUseAggressiveGC6`.
- **ACPI**: full DSDT + SSDT1-6 decompiled; `PEPD` (`NVDA6210`) `_DSM` UUIDs and the
  MTK SCPSYS domain tables decoded offline with `acpiexec`; `SSPM` (`NVDA8400`) at
  `0x1C8B0000` len `0x20000`, GSIs `0x3B4/0x3B6`.

## What is still missing (and why it needs Windows)

1. **The installed driver build** — Windows Update may ship an N1X `nvlddmkm.sys`/`nvpep.sys`
   newer than the public 616.00 / Surface MSI.
2. **SSPM / SCPSYS register state in D3 vs D0** — the exact register offsets inside
   `0x1C8B0000` and the SCPSYS block `0x1C87B000` that change when Windows gates the GPU.
   (Static RE could not resolve the doorbell offset; it is computed at runtime.)
3. **`nvpep` parameter block** — what Windows actually puts under
   `HKLM\SYSTEM\CurrentControlSet\Services\nvpep\Parameters` (our Linux defaults must match).
4. **The GPU PnP power caps** — whether Windows sees `D3Cold` support for `2e03` and what
   `DEVPKEY_Device_PowerData` reports (compare with `0002:01:00.0` NVMe, already captured).
5. **Live PCIe config space of `0002:01:00.0`** (carried over from the NVMe investigation —
   the root port `0002:00:00.0` was captured, the SSD was not).

## Commands (each is a single line, run in an **elevated** PowerShell unless noted)

> **Scripted form:** `scripts/windows/slu-gpu-extract.ps1` runs all of the below in order
> (preflight, driver build/hashes/copy-out, PnP power caps, `nvpep` params, D0 + Modern-Standby
> D3 `kd` dumps, PCIe config space, `MSPower_DeviceEnable`) and packs `C:\slu-gpu.zip`:
> `powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows\slu-gpu-extract.ps1`
> Flags: `-SkipD3` (no lid-close scheduled task), `-SkipKd` (skip all `kdARM64` steps).

### 1. Installed driver build + hashes

```powershell
Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Recurse -Include nvlddmkm.sys,nvpep.sys,nv_surface_woa.inf,nvpciflt.sys -ErrorAction SilentlyContinue | Select-Object FullName,Length,LastWriteTime | Format-List
```

```powershell
Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Recurse -Include nvlddmkm.sys,nvpep.sys,nv_surface_woa.inf -ErrorAction SilentlyContinue | ForEach-Object { "{0}  {1}" -f (Get-FileHash $_.FullName -Algorithm SHA256).Hash, $_.FullName }
```

Copy the files out (adjust the path from the listing above):

```powershell
mkdir C:\slu-gpu -Force; Copy-Item (Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Recurse -Include nvlddmkm.sys,nvpep.sys,nv_surface_woa.inf -ErrorAction SilentlyContinue | Select-Object -First 3).FullName C:\slu-gpu\; Get-ChildItem C:\slu-gpu
```

From WSL, hop them to the Linux side afterwards (base64 into a dotfiles/sensitive file, or
just zip and copy):

```powershell
Compress-Archive -Path C:\slu-gpu\* -DestinationPath C:\slu-gpu.zip -Force
```

### 2. GPU PnP power capabilities

```powershell
Get-PnpDevice -InstanceId "PCI\VEN_10DE&DEV_2E03*" | Get-PnpDeviceProperty | Where-Object { $_.KeyName -match "PowerData|D3Cold|S0Wakeup|CurrentLink|PowerState|PciDevice_" } | Format-Table KeyName,Data -AutoSize
```

```powershell
Get-PnpDevice -InstanceId "ACPI\NVDA6210*","ACPI\NVDA8400*" -ErrorAction SilentlyContinue | Format-Table InstanceId,Status,Class,FriendlyName -AutoSize
```

### 3. `nvpep` parameters (dump the whole key)

```powershell
reg query "HKLM\SYSTEM\CurrentControlSet\Services\nvpep\Parameters" /s > C:\slu-gpu\nvpep-params.txt; Get-Content C:\slu-gpu\nvpep-params.txt
```

### 4. Live registers via `kdARM64.exe -kl` (this already worked for the NVMe capture)

**Prerequisites — local kernel debugging must be enabled:**

- `kdARM64.exe` from the **ARM64 Windows SDK Debugging Tools** on PATH (run from an
  **elevated** prompt).
- `bcdedit /debug on` **and a reboot** — `-kl` (local kernel debug) refuses to attach
  without it. Check the current state with
  `bcdedit /enum "{current}" | findstr /i debug` (expect `debug Yes`); enable with
  `bcdedit /debug on` (elevated), then reboot.
- If you enabled it for the earlier NVMe capture and never turned it off, it is still on —
  just verify. Turn it back off afterwards with `bcdedit /debug off` + reboot.
- Local `-kl` needs no serial/network debug transport.

The SSPM window is `0x1C8B0000` (len `0x20000`); the SCPSYS/SPM block from the PEPD `_DSM`
is `0x1C87B000`. Read them **while the lid is closed / after the GPU is idle in D3**, and
again in D0 for comparison:

```powershell
kdARM64.exe -kl -c "!dd 0x1C87B000; !dd 0x1C8B0000; q"
```

```powershell
kdARM64.exe -kl -c "!dd 0x1C87B000; !dd 0x1C8B1000; !dd 0x1C8B2000; q"
```

**Use `!dd`, not `dd`.** Plain `dd` returns `????????` for physical addresses on this
platform (that is what made the earlier NVMe capture look impossible). The `!dd` extension
reads physical memory fine. Length syntax is `!dd <addr> L<dwords>` (a bare number is
ignored; default 0x80 bytes). `!pcitree` needs symbols we do not have offline and
`!pci` reads **segment 0 only**, so neither is a substitute.

Captured D0 values (2026-12-18, driver 621.24) for comparison: SCPSYS `0x1C87B000` has only
`+0x00=0x00074000`, `+0x04=0x0007403c`, `+0x14=0x2`, `+0x18=0x2` non-zero; SSPM `0x1C8B0000`
is a repeating 0x80-byte record (`+0x04=1`, `+0x10=1`, `+0x14=8`, `+0x18=0x00020003`,
`+0x20=0x0d`, `+0x24=0x20`, `+0x28=0x02010000`).

### 5. PCIe config space of `0002:01:00.0` (carried over)

`MCFG` segment 2 ECAM base is `0x000000f320000000`; bus 1 = `0xf320100000`.
Read `DevCtl2` (0x08), `LnkCtl` (0x10), `L1SubCap`/`L1SubCtl1`/`L1SubCtl2` (0x238+) —
the root port already showed `DevCtl2=0x0426` (`LTR_En=1`), `L1SubCtl1=0x0000500f`,
`L1SubCtl2=0x00000041`.

```powershell
kdARM64.exe -kl -c "!dd 0xF320100000; q"
```

Note (2026-12-18): segment 2 **bus 0** (`0xf320000000`, root port) reads fine with `!dd`,
but **bus 1** (`0xf320100000`, the NVMe) still returns `Physical memory read failed`. The
root port's L1SS capability is at config offset **`0x1F8`** (L1SubCap `0x1FC=0x00280a1f`,
L1SubCtl1 `0x200=0x0000500f`, L1SubCtl2 `0x204=0x00000041`) — not `0x238`.

### 6. Optional: confirm the GPU's D-state during Modern Standby

```powershell
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue | Where-Object { $_.InstanceName -match "VEN_10DE&DEV_2E03" } | Format-List
```

## What to hand back

- `C:\slu-gpu\` (the 3 driver files) + `nvpep-params.txt`
- the two `kdARM64` `dd` dumps of `0x1C87B000` / `0x1C8B0000` (D0 vs D3)
- the `Get-PnpDeviceProperty` output for the GPU
- the `0x0002:01:00.0` config-space dump

Drop them in `~/dotfiles/sensitive/` (sops-encrypted) or `/tmp/slu-gpu-ws/win/` on the
Linux side; the analysis notes live in `/tmp/slu-gpu-ws/notes/` (index:
`00-ASSESSMENT.md`).

## Already-doable on Linux (no Windows needed)

The PEPD `_DSM` payloads are **static AML packages** and can be evaluated offline:

```bash
cd /tmp/slu-gpu-ws/acpi && acpiexec -b "evaluate \PRB1" DSDT SSDT1 SSDT2 SSDT3 SSDT4 SSDT5 SSDT6 probe.aml
```

(`probe.asl` defines `PRB0..PRB6` wrappers around `\_SB.PEPD._DSM` for each UUID/function.)
