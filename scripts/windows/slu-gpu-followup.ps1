<#
  Surface Laptop Ultra - Windows GPU-rail FOLLOW-UP captures
  Round 2 after the first bundle: fills the gaps from slu-gpu-extract.ps1.

  Run from an ELEVATED PowerShell:
      powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\KyleP\Downloads\slu-gpu-followup.ps1

  Why each section exists (from round 1 results):
    A. Round 1 showed nvlddmkm 32.0.16.2124 (621.24) and TWO nvpep packages.
       Confirm which package is actually bound.
    B. DEVPKEY_Device_PowerData was truncated to "{56, 0, 0, 0...}" by Format-List.
       Dump the full blob as hex, plus the NVMe/root-port blobs for comparison.
    C. Windows has no NVDA8400 PnP node - enumerate all ACPI devices to find what
       SSPM is called on this side.
    D. MSPower_DeviceEnable returned nothing in round 1 - dump the whole class.
    E. kd -kl: "dd" cannot read physical memory on this box (all ??????????), so
       the register dumps are dead. Only kernel-virtual reads work. Probe the
       pci.sys / driver-object routes instead, and re-confirm what does work.

  Read-only. Writes into C:\slu-gpu\ and packs C:\slu-gpu-followup.zip.
#>

[CmdletBinding()]
param(
    [string]$OutDir = 'C:\slu-gpu',
    [switch]$SkipKd
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

function Section($n, $t) {
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor DarkGray
    Write-Host ('[{0}] {1}' -f $n, $t) -ForegroundColor Cyan
    Write-Host ('=' * 72) -ForegroundColor DarkGray
}
function Say($m)  { Write-Host "  $m" }
function Warn($m) { Write-Host "  ! $m" -ForegroundColor Yellow }
function Bad($m)  { Write-Host "  x $m" -ForegroundColor Red }

function Save($obj, $file) {
    $path = Join-Path $OutDir $file
    $obj | Out-File -FilePath $path -Encoding utf8 -Width 4096
    Say ('wrote {0} ({1} bytes)' -f $path, (Get-Item $path).Length)
}

function HexBlob($instanceId, $keyName) {
    $p = Get-PnpDeviceProperty -InstanceId $instanceId -KeyName $keyName -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    if ($p.Data -is [byte[]]) {
        return (($p.Data | ForEach-Object { $_.ToString('X2') }) -join ' ')
    }
    return ($p.Data -join ',')
}

# ---------------------------------------------------------------- preflight

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Bad 'Not elevated. Re-run from an Administrator PowerShell.'
    exit 1
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$transcript = Join-Path $OutDir 'followup-transcript.txt'
try { Start-Transcript -Path $transcript -Force | Out-Null } catch { Warn 'Start-Transcript failed (continuing)' }

Say ("elevated: yes   user: {0}" -f $id.Name)
Say ("host: {0}   os: {1}" -f $env:COMPUTERNAME, (Get-CimInstance Win32_OperatingSystem).Caption)
Say ("output dir: $OutDir")

# ================================================================ A. active driver identity

Section 'A' 'Which driver package is actually bound'

$gpuId  = (Get-PnpDevice | Where-Object InstanceId -match 'VEN_10DE&DEV_2E03' | Select-Object -First 1).InstanceId
$pepId  = (Get-PnpDevice | Where-Object InstanceId -match 'NVDA6210'           | Select-Object -First 1).InstanceId
$nvmeId = (Get-PnpDevice | Where-Object InstanceId -match 'VEN_15B7&DEV_5050' | Select-Object -First 1).InstanceId

Say "gpu  instance: $gpuId"
Say "pep  instance: $pepId"
Say "nvme instance: $nvmeId"

$keys = @(
    'DEVPKEY_Device_DriverInfPath',
    'DEVPKEY_Device_DriverVersion',
    'DEVPKEY_Device_DriverDate',
    'DEVPKEY_Device_DriverProvider',
    'DEVPKEY_Device_DriverDesc',
    'DEVPKEY_Device_DriverProblemCode',
    'DEVPKEY_Device_Service'
)

$rows = @()
foreach ($inst in @($gpuId, $pepId, $nvmeId)) {
    if (-not $inst) { continue }
    $props = Get-PnpDeviceProperty -InstanceId $inst -KeyName $keys -ErrorAction SilentlyContinue
    foreach ($p in $props) {
        $rows += ('{0}  |  {1}  =  {2}' -f $inst, ($p.KeyName -replace '^DEVPKEY_Device_', ''), ($p.Data -join ','))
    }
}
if ($rows) {
    Save $rows 'A-bound-drivers.txt'
    $rows | ForEach-Object { Say "  $_" }
} else { Warn 'no driver properties returned' }

$signed = Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue |
          Where-Object { $_.DeviceName -match 'NVIDIA' } |
          Select-Object DeviceName, DriverVersion, DriverDate, InfName, IsSigned
if ($signed) {
    Save ($signed | Format-Table -AutoSize) 'A-signed-drivers.txt'
    $signed | ForEach-Object { Say ('  {0}  {1}  {2}' -f $_.DeviceName, $_.DriverVersion, $_.InfName) }
}

# published-name (oemNN.inf) <-> DriverStore folder mapping
try {
    $pnputil = & pnputil /enum-drivers 2>&1
    Save $pnputil 'A-pnputil-drivers.txt'
    # show just the NVIDIA-ish blocks
    $lines = @($pnputil)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match 'nvpep|nvlddmkm|nv_surface_woa') {
            $s = [Math]::Max(0, $i - 6)
            $e = [Math]::Min($lines.Count - 1, $i + 3)
            ($lines[$s..$e] -join "`n") -split "`n" | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            Write-Host ''
        }
    }
} catch { Warn ('pnputil /enum-drivers failed: {0}' -f $_.Exception.Message) }

# ================================================================ B. PowerData blobs as hex

Section 'B' 'DEVPKEY_Device_PowerData as full hex (was truncated in round 1)'

$targets = @()
if ($gpuId)  { $targets += @{ Name = 'GPU  10de:2e03'; Id = $gpuId } }
if ($nvmeId) { $targets += @{ Name = 'NVMe 15b7:5050'; Id = $nvmeId } }

$rpId = (Get-PnpDevice | Where-Object InstanceId -match 'VEN_10DE&DEV_22CE' | Select-Object -First 1).InstanceId
if ($rpId) { $targets += @{ Name = 'RP   10de:22ce'; Id = $rpId } }

$out = @()
foreach ($t in $targets) {
    foreach ($k in @('DEVPKEY_Device_PowerData', 'DEVPKEY_PciDevice_D3ColdSupport', 'DEVPKEY_PciDevice_SupportedLinkSubState', 'DEVPKEY_PciDevice_CurrentLinkWidth', 'DEVPKEY_PciDevice_CurrentLinkSpeed')) {
        $hex = HexBlob $t.Id $k
        if ($hex) {
            $out += ('{0}  {1}  =  {2}' -f $t.Name, ($k -replace '^DEVPKEY_(Device|PciDevice)_', ''), $hex)
        }
    }
    $out += ''
}
if ($out) {
    Save $out 'B-powerdata-hex.txt'
    $out | Where-Object { $_ } | ForEach-Object { Say "  $_" }
} else { Warn 'no PowerData blobs returned' }

# ================================================================ C. all ACPI devices

Section 'C' 'All ACPI device instance IDs (find the SSPM node name)'

$acpi = Get-PnpDevice -ErrorAction SilentlyContinue |
        Where-Object InstanceId -like 'ACPI\*' |
        Select-Object InstanceId, Status, Class, FriendlyName |
        Sort-Object InstanceId
if ($acpi) {
    Save ($acpi | Format-Table -AutoSize) 'C-acpi-devices.txt'
    Say ('{0} ACPI device(s)' -f @($acpi).Count)
    $acpi | Where-Object { $_.InstanceId -match 'NVDA|SSPM|HFRP|SVP0|NH1X|NMAP|MSHW' } |
        ForEach-Object { Say ('  {0,-28} {1,-6} {2}' -f $_.InstanceId, $_.Status, $_.FriendlyName) }
} else { Warn 'no ACPI devices enumerated' }

# ================================================================ D. MSPower classes (full)

Section 'D' 'MSPower_DeviceEnable / WakeEnable - full class dump'

foreach ($cls in 'MSPower_DeviceEnable', 'MSPower_DeviceWakeEnable') {
    $all = Get-CimInstance -Namespace root\wmi -ClassName $cls -ErrorAction SilentlyContinue
    if (-not $all) { Warn ("{0}: class returned nothing" -f $cls); continue }
    $file = 'D-{0}.txt' -f $cls
    Save ($all | Format-Table InstanceName, Enable -AutoSize) $file
    $hit = @($all) | Where-Object { $_.InstanceName -match '10DE&DEV_2E03|15B7&DEV_5050|NVDA6210' }
    Say ('  {0}: {1} entries, {2} relevant' -f $cls, @($all).Count, @($hit).Count)
    $hit | ForEach-Object { Say ('    {0}  Enable={1}' -f $_.InstanceName, $_.Enable) }
}

# ================================================================ E. kd probes

Section 'E' 'kd -kl probes (physical reads are dead - use kernel-virtual routes)'

$Kd = $null
if (-not $SkipKd) {
    $cmd = Get-Command kdARM64.exe -ErrorAction SilentlyContinue
    if ($cmd) { $Kd = $cmd.Source }
    else {
        foreach ($r in @('C:\Program Files (x86)\Windows Kits\10\Debuggers\arm64', 'C:\Program Files\Windows Kits\10\Debuggers\arm64', 'C:\Program Files (x86)\Windows Kits\10\Debuggers\x64', 'C:\Program Files\Windows Kits\10\Debuggers\x64')) {
            foreach ($exe in 'kdARM64.exe', 'kd.exe') {
                $p = Join-Path $r $exe
                if (Test-Path $p) { $Kd = $p; break }
            }
            if ($Kd) { break }
        }
    }
    # WinDbg Store app ships kd under WindowsApps
    if (-not $Kd) {
        $p = Get-ChildItem 'C:\Program Files\WindowsApps' -Filter 'kd*.exe' -Recurse -ErrorAction SilentlyContinue |
             Where-Object FullName -match 'arm64' | Select-Object -First 1
        if ($p) { $Kd = $p.FullName }
    }
}
if ($Kd) { Say "kd: $Kd" } else { Warn 'kdARM64.exe not found' }

function Invoke-Kd([string]$CmdLine, [string]$OutFile) {
    $path = Join-Path $OutDir $OutFile
    Say ('kd -kl -c "{0}"' -f $CmdLine)
    & $Kd -kl -c $CmdLine 2>&1 | Out-File -FilePath $path -Encoding utf8 -Width 4096
    $len = (Get-Item $path).Length
    Say ('wrote {0} ({1} bytes)' -f $path, $len)
    # show only the interesting lines (skip the Extensions Gallery preamble)
    Get-Content $path | Where-Object { $_ -notmatch 'Extensions Gallery|Repository|NatVis|Nuget|Configuring|^$' } |
        Select-Object -First 40 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
}

if ($SkipKd -or -not $Kd) {
    Warn 'skipped kd probes'
} else {
    $probe = (& $Kd -kl -c '.echo ATTACH_OK; q' 2>&1) -join "`n"
    if ($probe -match 'ATTACH_OK') {
        Say 'kd -kl attach: OK'

        # E1: which modules are loaded (confirms the bound driver build)
        Invoke-Kd 'lmvm nvpep; lmvm nvlddmkm; q' 'E1-lmvm.txt'

        # E2: driver object -> device objects (nvpep's PDO/FDO)
        Invoke-Kd '!drvobj nvpep 2; q' 'E2-drvobj-nvpep.txt'

        # E3: PCI tree + config space through pci.sys (no physical read)
        Invoke-Kd '!pcitree; q' 'E3-pcitree.txt'
        Invoke-Kd '!pci 1 0 0; q' 'E3-pci-1-0-0.txt'

        # E4: physical read control - confirm dd still fails (documents the dead end)
        Invoke-Kd 'dd 0x1C87B000 L0x10; q' 'E4-dd-control.txt'

        # E5: does !dd / !kext.dd exist at all on this build?
        Invoke-Kd '!dd 0x1C87B000; q' 'E5-dd-ext.txt'
    } else {
        Bad 'kd -kl did not attach (no ATTACH_OK) - is local kernel debug still on?'
        Warn ('probe: {0}' -f ($probe -replace "`r?`n", ' | '))
    }
}

# MMIO access check: only RWEverything can read physical memory on this box
Section 'E6' 'Physical-memory reader availability'
$rwe = @(
    'C:\Program Files\RWEverything\RW.exe',
    'C:\Program Files (x86)\RWEverything\RW.exe',
    'C:\Rw\Rw.exe'
) | Where-Object { Test-Path $_ }
if ($rwe) { Say ('RWEverything: {0}' -f ($rwe -join ', ')) }
else { Warn 'RWEverything not found - it is the only route for the 0x1C87B000 / 0x1C8B0000 MMIO windows' }

# ================================================================ pack

Section 'PACK' 'Archive'

try { Stop-Transcript | Out-Null } catch {}

$zip = 'C:\slu-gpu-followup.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
$items = Get-ChildItem $OutDir -File | Where-Object { $_.Name -match '^(A|B|C|D|E|followup)-' }
if ($items) {
    Compress-Archive -Path $items.FullName -DestinationPath $zip -Force
    Say ('{0}  ({1:N0} bytes)' -f $zip, (Get-Item $zip).Length)
    $items | Sort-Object Name | ForEach-Object { Say ('  {0,10}  {1}' -f $_.Length, $_.Name) }
} else {
    Warn 'no follow-up files produced'
}

Write-Host ''
Write-Host '  Copy C:\slu-gpu-followup.zip to the Linux side (/tmp/slu-gpu-ws/win/).' -ForegroundColor Green
Write-Host '  Local kernel debug is left as-is; turn it off when done:  bcdedit /debug off  (then reboot)' -ForegroundColor Green
Write-Host ''
