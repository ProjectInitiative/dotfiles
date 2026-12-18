<#
  Surface Laptop Ultra - Windows GPU-rail (10de:2e03) extraction
  Companion to docs/surface-ultra-windows-gpu-rail-extract.md

  Run from an ELEVATED PowerShell on the Surface:
      powershell -NoProfile -ExecutionPolicy Bypass -File .\slu-gpu-extract.ps1

  Read-only. Collects into C:\slu-gpu\ and packs C:\slu-gpu.zip.
  Prerequisite: local kernel debug already on (bcdedit /debug on + reboot).
#>

[CmdletBinding()]
param(
    [string]$OutDir = 'C:\slu-gpu',
    [switch]$SkipD3,          # skip the Modern Standby scheduled-task capture
    [switch]$SkipKd           # skip all kdARM64.exe steps
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------- helpers

function Section($n, $t) {
    Write-Host ''
    Write-Host ("=" * 72) -ForegroundColor DarkGray
    Write-Host ("[{0}] {1}" -f $n, $t) -ForegroundColor Cyan
    Write-Host ("=" * 72) -ForegroundColor DarkGray
}

function Say($m)  { Write-Host "  $m" }
function Warn($m) { Write-Host "  ! $m" -ForegroundColor Yellow }
function Bad($m)  { Write-Host "  x $m" -ForegroundColor Red }

function Save($obj, $file, $encoding = 'utf8') {
    $path = Join-Path $OutDir $file
    $obj | Out-File -FilePath $path -Encoding $encoding -Width 4096
    Say ("wrote {0} ({1} bytes)" -f $path, (Get-Item $path).Length)
}

# ---------------------------------------------------------------- preflight

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Bad 'Not elevated. Re-run from an Administrator PowerShell.'
    exit 1
}
Say ("elevated: yes   user: {0}" -f $id.Name)
Say ("host: {0}   os: {1}" -f $env:COMPUTERNAME, (Get-CimInstance Win32_OperatingSystem).Caption)

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Say "output dir: $OutDir"

# local kernel debug state (do not toggle it - the operator owns that)
$bcd = (& bcdedit /enum '{current}' 2>&1) -join "`n"
if ($bcd -match '(?im)^\s*debug\s+Yes\s*$') {
    Say 'local kernel debug: ON (debug Yes)'
} else {
    Warn 'local kernel debug: NOT enabled (bcdedit /debug on + reboot required for kd -kl)'
}

# kdARM64.exe resolution
$Kd = $null
if (-not $SkipKd) {
    $cmd = Get-Command kdARM64.exe -ErrorAction SilentlyContinue
    if ($cmd) {
        $Kd = $cmd.Source
    } else {
        $roots = @(
            'C:\Program Files (x86)\Windows Kits\10\Debuggers\arm64',
            'C:\Program Files\Windows Kits\10\Debuggers\arm64',
            'C:\Program Files (x86)\Windows Kits\10\Debuggers\x64',
            'C:\Program Files\Windows Kits\10\Debuggers\x64'
        )
        foreach ($r in $roots) {
            foreach ($exe in 'kdARM64.exe', 'kd.exe') {
                $p = Join-Path $r $exe
                if (Test-Path $p) { $Kd = $p; break }
            }
            if ($Kd) { break }
        }
    }
    if ($Kd) { Say "kd: $Kd" } else { Warn 'kdARM64.exe not found (PATH or Windows Kits Debuggers) - kd steps will be skipped' }
}

function Invoke-Kd([string]$CmdLine, [string]$OutFile) {
    # proven form from the NVMe capture: synchronous, output piped to a file
    $path = Join-Path $OutDir $OutFile
    Say ("kd -kl -c `"{0}`"" -f $CmdLine)
    & $Kd -kl -c $CmdLine 2>&1 | Out-File -FilePath $path -Encoding utf8 -Width 4096
    $len = (Get-Item $path).Length
    if ($len -eq 0) {
        Warn ("{0} is empty - local kd did not attach (or dd failed)" -f $OutFile)
    } else {
        Say ("wrote {0} ({1} bytes)" -f $path, $len)
        Get-Content $path | Select-Object -First 12 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    }
}

# ================================================================ 1. driver build

Section 1 'Installed NVIDIA driver build + hashes + copy out'

$drvFilter = @('nvlddmkm.sys', 'nvpep.sys', 'nv_surface_woa.inf', 'nvpciflt.sys')
$repo = 'C:\Windows\System32\DriverStore\FileRepository'

$files = Get-ChildItem $repo -Recurse -Include $drvFilter -ErrorAction SilentlyContinue
if (-not $files) { Bad "no matching driver files under $repo" } else {
    Say ("{0} matching file(s) in DriverStore" -f $files.Count)

    Save ($files | Select-Object FullName, Length, LastWriteTime | Format-List) '01-driver-files.txt'

    $hashes = $files | ForEach-Object {
        '{0}  {1,12}  {2}' -f (Get-FileHash $_.FullName -Algorithm SHA256).Hash, $_.Length, $_.FullName
    }
    Save $hashes '01-hashes.txt'

    # namespace copies by driver-store folder so two builds don't clobber each other
    foreach ($f in $files) {
        $d = Join-Path $OutDir $f.Directory.Name
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        Copy-Item $f.FullName -Destination $d -Force
    }
    Say ("copied {0} file(s) into {1}\<driverstore-folder>\" -f $files.Count, $OutDir)

    # quick build-version readout (FileVersionInfo survives even if WU swapped the store)
    $ver = $files | Where-Object Name -eq 'nvlddmkm.sys' | ForEach-Object {
        $vi = $_.VersionInfo
        '{0}  {1}  ({2})' -f $_.FullName, $vi.FileVersion, $vi.ProductVersion
    }
    Save $ver '01-nvlddmkm-versions.txt'
    Say ''
    $ver | ForEach-Object { Say "  $_" }
}

# ================================================================ 2. PnP power caps

Section 2 'GPU PnP power capabilities + ACPI nodes'

$gpuProps = Get-PnpDevice | Where-Object InstanceId -match 'VEN_10DE&DEV_2E03' |
    Get-PnpDeviceProperty -ErrorAction SilentlyContinue |
    Where-Object { $_.KeyName -match 'PowerData|D3Cold|S0Wakeup|CurrentLink|PowerState|PciDevice_|PowerRelations|Removal' }

if ($gpuProps) {
    Save ($gpuProps | Format-List KeyName, Data) '02-gpu-pnp-power.txt'
    $gpuProps | ForEach-Object { Say ("  {0} = {1}" -f $_.KeyName, ($_.Data -join ',')) }
} else { Warn 'no PnP properties matched for VEN_10DE&DEV_2E03' }

$acpiNodes = Get-PnpDevice | Where-Object InstanceId -match 'NVDA6210|NVDA8400'
if ($acpiNodes) {
    Save ($acpiNodes | Format-Table InstanceId, Status, Class, FriendlyName -AutoSize) '02-acpi-nodes.txt'
    $acpiNodes | ForEach-Object { Say ("  {0}  {1}  {2}" -f $_.InstanceId, $_.Status, $_.FriendlyName) }
} else { Warn 'no ACPI NVDA6210 / NVDA8400 nodes found' }

# ================================================================ 3. nvpep params

Section 3 'nvpep (and nvlddmkm) service parameters'

foreach ($svc in 'nvpep', 'nvlddmkm') {
    $key = "HKLM\SYSTEM\CurrentControlSet\Services\$svc"
    $out = Join-Path $OutDir ("03-{0}-params.txt" -f $svc)
    $res = & reg query $key /s 2>&1
    $res | Out-File -FilePath $out -Encoding utf8 -Width 4096
    Say ("wrote {0} ({1} lines)" -f $out, @($res).Count)
    if ($res -match 'ERROR:') { Warn ("reg query {0} reported an error (key may not exist)" -f $key) }
    else { @($res) | Select-Object -First 25 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
}

# ================================================================ 4. kd D0

Section 4 'Live registers (D0) via kdARM64 -kl'

if ($SkipKd -or -not $Kd) {
    Warn 'skipped kd steps'
} else {
    # preflight: does -kl attach at all?
    $probe = (& $Kd -kl -c '.echo ATTACH_OK; q' 2>&1) -join "`n"
    if ($probe -match 'ATTACH_OK') {
        Say 'kd -kl attach: OK'
        Invoke-Kd 'dd 0x1C87B000 L0x40; dd 0x1C8B0000 L0x40; q'        '04-kd-d0-scpsys-sspm.txt'
        Invoke-Kd 'dd 0x1C87B000 L0x40; dd 0x1C8B1000 L0x40; dd 0x1C8B2000 L0x40; q' '04-kd-d0-scpsys-sspm2.txt'
    } else {
        Bad 'kd -kl did not attach (expected "ATTACH_OK"). Is local kernel debug on + rebooted?'
        Warn ("probe output: {0}" -f ($probe -replace "`r?`n", ' | '))
    }
}

# ================================================================ 4b. D3 via Modern Standby

Section 4b 'Live registers (D3) during Modern Standby'

if ($SkipD3) {
    Warn 'skipped (-SkipD3)'
} elseif ($SkipKd -or -not $Kd) {
    Warn 'skipped (no kd)'
} else {
    $d3ps1 = Join-Path $OutDir 'd3.ps1'
    $d3out = Join-Path $OutDir '04-kd-d3.txt'
    $body = @"
Start-Sleep -Seconds 25
& '$Kd' -kl -c "dd 0x1C87B000 L0x40; dd 0x1C8B0000 L0x40; q" 2>&1 |
    Out-File -FilePath '$d3out' -Encoding utf8 -Width 4096
"@
    Set-Content -Path $d3ps1 -Value $body -Encoding utf8
    Say "wrote $d3ps1"

    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
                 -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $d3ps1)
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(45)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                 -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName 'slu-kd-d3' -Action $action -Trigger $trigger `
        -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    Say 'scheduled task "slu-kd-d3" registered (fires ~45 s from now, as SYSTEM)'

    Write-Host ''
    Write-Host '  >>> CLOSE THE LID NOW, wait ~3 minutes, then reopen and press Enter.' -ForegroundColor Green
    [void](Read-Host '  Press Enter once you have reopened the lid')

    if (Test-Path $d3out) {
        $len = (Get-Item $d3out).Length
        Say ("{0} = {1} bytes" -f $d3out, $len)
        if ($len -gt 0) { Get-Content $d3out | Select-Object -First 12 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
        else { Warn 'D3 dump is empty - Windows deferred the task to resume. Note D3 as uncollected.' }
    } else {
        Warn ("{0} was never created - task did not run during standby." -f $d3out)
        Warn 'Fallback: we work from the D0 dump + nvpep parameters.'
    }
    Unregister-ScheduledTask -TaskName 'slu-kd-d3' -Confirm:$false -ErrorAction SilentlyContinue
    Say 'scheduled task removed'
}

# ================================================================ 5. PCIe config space

Section 5 'PCIe config space of 0002:01:00.0 (ECAM seg 2, bus 1 = 0xf320100000)'

if ($SkipKd -or -not $Kd) {
    Warn 'skipped'
} else {
    Invoke-Kd 'dd 0xf320100000 L0x60; dd 0xf320100238 L0x20; q' '05-kd-pcie-0002-01.txt'
}

# ================================================================ 6. MSPower

Section 6 'MSPower_DeviceEnable (GPU D-state hint)'

$mp = Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
      Where-Object { $_.InstanceName -match 'VEN_10DE&DEV_2E03' }
if ($mp) {
    Save ($mp | Format-List) '06-mspower.txt'
    $mp | ForEach-Object { Say ("  {0}  Enable={1}" -f $_.InstanceName, $_.Enable) }
} else { Warn 'MSPower_DeviceEnable returned nothing for the GPU' }

# ================================================================ 7. pack

Section 7 'Pack'

$zip = 'C:\slu-gpu.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip -Force
Say ("{0}  ({1:N0} bytes)" -f $zip, (Get-Item $zip).Length)

Write-Host ''
Say 'contents:'
Get-ChildItem $OutDir -Recurse -File | Sort-Object FullName |
    ForEach-Object { Write-Host ("    {0,10}  {1}" -f $_.Length, $_.FullName.Substring($OutDir.Length + 1)) }

Write-Host ''
Write-Host '  Next: copy C:\slu-gpu.zip to the Linux side (/tmp/slu-gpu-ws/win/ or sops into' -ForegroundColor Green
Write-Host '  ~/dotfiles/sensitive/slu-gpu.enc.yaml), then turn debug back off:' -ForegroundColor Green
Write-Host '    bcdedit /debug off   (then reboot)' -ForegroundColor Green
Write-Host ''
