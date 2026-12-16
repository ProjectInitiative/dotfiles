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
