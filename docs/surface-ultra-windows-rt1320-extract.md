# Surface Laptop Ultra — Windows RT1320 Speaker DSP & Tuning Extraction

Use this guide when booted into Windows (or WSL on Windows) to extract the per-amp RT1320 DSP firmware and RAE tuning blobs (`rt1320_*.dat`) so Linux can run the speakers at full Windows loudness (`-1.5 dB` instead of the `-9 dB` ROM safety cap) with full-range voicing.

## Option A: Run directly from WSL (recommended)

1. Pull the latest `dotfiles` and `nixos-on-arm` in WSL.
2. Run `extract.py` from `ikegam/surface-ultra-misc` against `/mnt/c/Windows`:

```bash
mkdir -p /tmp/rt1320-fw && curl -fsSL https://raw.githubusercontent.com/ikegam/surface-ultra-misc/48f05294479024a3b8d7701f0b0129db6d790cc2/speaker-amp/extract.py -o /tmp/extract.py && python3 /tmp/extract.py /mnt/c/Windows /tmp/rt1320-fw && ls -lh /tmp/rt1320-fw
```

This produces `rt1320_*.dat` files (typically `rt1320_1.dat`, `rt1320_2.dat`, or model-named `.dat` files) in `/tmp/rt1320-fw`.

## Option B: Copy raw files from Windows if `python3` / `extract.py` isn't handy

From PowerShell (or WSL `/mnt/c/Windows/System32/DriverStore/FileRepository/`), find and copy:
- `RTKDAT_10EC.dat`
- `RtkSdcaXu.sys`

Drop them into a temporary folder in `dotfiles` (e.g. `/tmp/rt1320-raw/`) and run `extract.py` on Linux.

## Encrypt & Hopscotch Back to Linux

1. In `~/dotfiles` (in WSL or Linux), inspect the extracted `.dat` filenames in `/tmp/rt1320-fw`.
2. Base64-encode them and add them to `sensitive/slu-firmware.enc.yaml` (or encrypt a new `sensitive/slu-rt1320.enc.yaml` using `sops`, which matches `sensitive/[^/]+\.yaml$` in `.sops.yaml` for `*master_key` and `*sensitive_not_secret`):

```bash
python3 -c 'import glob, base64, yaml, os; d={os.path.basename(p): base64.b64encode(open(p,"rb").read()).decode() for p in sorted(glob.glob("/tmp/rt1320-fw/rt1320_*.dat"))}; print(yaml.safe_dump(d))' > /tmp/slu-rt1320.yaml && sops -e /tmp/slu-rt1320.yaml > ~/dotfiles/sensitive/slu-rt1320.enc.yaml && rm /tmp/slu-rt1320.yaml
```

3. Commit and push `~/dotfiles`, then back on NixOS Linux pull `dotfiles` and ask the agent to wire `sensitive/slu-rt1320.enc.yaml` + `ikegam/surface-ultra-misc` `speaker-amp/module` (`snd-soc-rt1320-sdw.ko`, `speaker-amp-gain`, `61-surface-ultra-amp.rules`).

---

## Optional: Capture Touchpad (`MSHW0734` / `04F3:3358`) Init / Palm-Rejection Info from WSL

While in WSL on Windows, dump the `MSHW0734` driver INF / registry settings (and check `DriverStore` for the ELAN/PTP `.inf`) to see what `SetFeature` command Windows sends at boot:

```bash
powershell.exe -Command 'Get-PnpDevice -InstanceId "*MSHW0734*" | Get-PnpDeviceProperty | Format-Table KeyName, Data -AutoSize' && reg.exe query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\MSHW0734" /s
```

## Optional: Idle Power & Modern Standby Reference (`sleepstudy`)

In an elevated PowerShell/CMD (or via `powershell.exe`), generate a Windows Sleep Study report to see Windows' exact idle/Modern Standby watt draw and gated subsystems for comparison with Linux's ~20 W idle floor:

```bash
powershell.exe -Command 'powercfg /sleepstudy /output C:\sleepstudy-report.html' && cp /mnt/c/sleepstudy-report.html ~/dotfiles/docs/
```


