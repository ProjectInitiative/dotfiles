<#
  Surface Laptop Ultra - Windows GPU-rail ROUND 3: physical memory reads

  THE FINDING THAT UNBLOCKS EVERYTHING:
    round 2 proved   dd 0x1C87B000        ->  ????????   (dead)
                     !dd 0x1C87B000       ->  00074000 0007403c ...  (WORKS!)

  So the whole "physical memory is unreadable on this box" conclusion was wrong -
  only the built-in `dd` fails. The `!dd` extension reads physical memory fine, which
  means the SCPSYS / SSPM / ECAM windows the runbook wanted are all reachable.

  Run from an ELEVATED PowerShell:
      powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\KyleP\Downloads\slu-gpu-mmio.ps1

  Optional: -SkipD3 to skip the lid-close Modern Standby capture.

  Read-only. Writes into C:\slu-gpu\ and packs C:\slu-gpu-mmio.zip.
#>

[CmdletBinding()]
param(
    [string]$OutDir = 'C:\slu-gpu',
    [switch]$SkipD3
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

# ---------------------------------------------------------------- preflight

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Bad 'Not elevated. Re-run from an Administrator PowerShell.'
    exit 1
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$transcript = Join-Path $OutDir 'mmio-transcript.txt'
try { Start-Transcript -Path $transcript -Force | Out-Null } catch { Warn 'Start-Transcript failed (continuing)' }

Say ("elevated: yes   user: {0}" -f $id.Name)
Say ("host: {0}   os: {1}" -f $env:COMPUTERNAME, (Get-CimInstance Win32_OperatingSystem).Caption)

$Kd = $null
$cmd = Get-Command kdARM64.exe -ErrorAction SilentlyContinue
if ($cmd) { $Kd = $cmd.Source }
if (-not $Kd) {
    foreach ($r in @('C:\Program Files (x86)\Windows Kits\10\Debuggers\arm64', 'C:\Program Files\Windows Kits\10\Debuggers\arm64', 'C:\Program Files (x86)\Windows Kits\10\Debuggers\x64', 'C:\Program Files\Windows Kits\10\Debuggers\x64')) {
        foreach ($exe in 'kdARM64.exe', 'kd.exe') {
            $p = Join-Path $r $exe
            if (Test-Path $p) { $Kd = $p; break }
        }
        if ($Kd) { break }
    }
}
if (-not $Kd) {
    $p = Get-ChildItem 'C:\Program Files\WindowsApps' -Filter 'kd*.exe' -Recurse -ErrorAction SilentlyContinue |
         Where-Object FullName -match 'arm64' | Select-Object -First 1
    if ($p) { $Kd = $p.FullName }
}
if (-not $Kd) { Bad 'kdARM64.exe not found - cannot read physical memory. Aborting.'; exit 1 }
Say "kd: $Kd"

$probe = (& $Kd -kl -c '.echo ATTACH_OK; q' 2>&1) -join "`n"
if ($probe -notmatch 'ATTACH_OK') {
    Bad 'kd -kl did not attach (no ATTACH_OK). Is local kernel debug still on? (bcdedit /debug on + reboot)'
    Warn ("probe: {0}" -f ($probe -replace "`r?`n", ' | '))
    exit 1
}
Say 'kd -kl attach: OK'

# ---------------------------------------------------------------- helpers

function DdCmds([uint64]$start, [int]$bytes) {
    # !dd prints 0x80 bytes by default; chain them at 0x80 stride
    $cmds = @()
    for ($o = 0; $o -lt $bytes; $o += 0x80) {
        $cmds += ('!dd 0x{0:X}' -f ($start + [uint64]$o))
    }
    return ($cmds -join '; ')
}

function Invoke-Kd([string]$CmdLine, [string]$OutFile) {
    $path = Join-Path $OutDir $OutFile
    Say ('kd -kl -c "<{0} chars>" -> {1}' -f $CmdLine.Length, $OutFile)
    & $Kd -kl -c ($CmdLine + '; q') 2>&1 | Out-File -FilePath $path -Encoding utf8 -Width 4096
    $len = (Get-Item $path).Length
    Say ('wrote {0} ({1} bytes)' -f $path, $len)
    # print only the register lines (skip the gallery preamble / NatVis noise)
    Get-Content $path | Where-Object { $_ -match '^#?[0-9a-f]{8}`?[0-9a-f]{0,8} ' -or $_ -match 'Reading initial command' } |
        Select-Object -First 60 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
}

# ================================================================ F0. !dd length syntax probe

Section 'F0' '!dd length-syntax probe (so later runs can do one call per window)'

Invoke-Kd '!dd 0x1C87B000 L0x100' 'F0-dd-length-probe.txt'
Invoke-Kd '!dd 0x1C87B000 0x100'  'F0-dd-length-probe2.txt'

# ================================================================ F1. SCPSYS block

Section 'F1' 'SCPSYS / SPM block 0x1C87B000 (0x200 bytes)'

Invoke-Kd (DdCmds 0x1C87B000 0x200) 'F1-scpsys-1c87b000.txt'

# ================================================================ F2. SSPM head

Section 'F2' 'SSPM window 0x1C8B0000 head (0x400 bytes)'

Invoke-Kd (DdCmds 0x1C8B0000 0x400) 'F2-sspm-head.txt'

# ================================================================ F3. SSPM page sweep

Section 'F3' 'SSPM window 0x1C8B0000 sweep, 0x1000 stride across 0x20000 (find the live pages)'

$coarse = @()
for ($o = 0; $o -lt 0x20000; $o += 0x1000) { $coarse += ('!dd 0x{0:X}' -f (0x1C8B0000 + $o)) }
Invoke-Kd ($coarse -join '; ') 'F3-sspm-coarse-sweep.txt'

# ================================================================ F4. nvpep registry offsets

Section 'F4' 'nvpep Parameters offsets (DVFSRC=0x12FC00, CpuIdle/SuspendMode=0x12FF00)'

# The offsets do not fit inside the 0x1C8B0000+0x20000 window, so try each plausible base.
$candidates = @(
    @{ Addr = 0x1C9DFC00; Note = 'SSPM base 0x1C8B0000 + 0x12FC00 (DVFSRC)' },
    @{ Addr = 0x1C9DFF00; Note = 'SSPM base 0x1C8B0000 + 0x12FF00 (CpuIdle/SuspendMode)' },
    @{ Addr = 0x1C9AAC00; Note = 'SCPSYS base 0x1C87B000 + 0x12FC00 (DVFSRC)' },
    @{ Addr = 0x1C9AAF00; Note = 'SCPSYS base 0x1C87B000 + 0x12FF00 (CpuIdle/SuspendMode)' }
)
$out = @()
foreach ($c in $candidates) {
    $out += ('# {0}  ->  0x{1:X8}' -f $c.Note, $c.Addr)
}
$out | Out-File -FilePath (Join-Path $OutDir 'F4-notes.txt') -Encoding utf8
$cand = ($candidates | ForEach-Object { '!dd 0x{0:X}' -f $_.Addr }) -join '; '
Invoke-Kd $cand 'F4-nvpep-offsets.txt'

# ================================================================ F5. ECAM seg 2 bus 1 (NVMe)

Section 'F5' 'ECAM segment 2 bus 1 = 0002:01:00.0 NVMe config space (0xf320100000, 0x280)'

Invoke-Kd (DdCmds 0xF320100000 0x280) 'F5-ecam-0002-01-00-0.txt'

# ================================================================ F6. ECAM seg 2 bus 0 (root port)

Section 'F6' 'ECAM segment 2 bus 0 = 0002:00:00.0 root port config space (0xf320000000, 0x280)'

Invoke-Kd (DdCmds 0xF320000000 0x280) 'F6-ecam-0002-00-00-0.txt'

# ================================================================ G. D3 via Modern Standby

Section 'G' 'D3 register capture during Modern Standby (!dd, scheduled task)'

if ($SkipD3) {
    Warn 'skipped (-SkipD3)'
} else {
    $d3ps1 = Join-Path $OutDir 'd3-mmio.ps1'
    $d3out = Join-Path $OutDir 'G1-kd-d3.txt'
    $d3cmd = (DdCmds 0x1C87B000 0x100) + '; ' + (DdCmds 0x1C8B0000 0x100) + '; !dd 0x1C9DFC00; !dd 0x1C9DFF00; !dd 0x1C9AAC00; !dd 0x1C9AAF00'
    $body = @"
Start-Sleep -Seconds 25
& '$Kd' -kl -c "$d3cmd; q" 2>&1 | Out-File -FilePath '$d3out' -Encoding utf8 -Width 4096
"@
    Set-Content -Path $d3ps1 -Value $body -Encoding utf8
    Say "wrote $d3ps1"

    $action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $d3ps1)
    $trigger  = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(45)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName 'slu-kd-d3-mmio' -Action $action -Trigger $trigger -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    Say 'scheduled task "slu-kd-d3-mmio" registered (fires ~45 s from now as SYSTEM)'

    Write-Host ''
    Write-Host '  >>> CLOSE THE LID NOW, wait ~3 minutes, then reopen and press Enter.' -ForegroundColor Green
    [void](Read-Host '  Press Enter once you have reopened the lid')

    if (Test-Path $d3out) {
        $len = (Get-Item $d3out).Length
        Say ('{0} = {1} bytes' -f $d3out, $len)
        if ($len -gt 0) {
            Get-Content $d3out | Where-Object { $_ -match '^#?[0-9a-f]{8}' } | Select-Object -First 30 |
                ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        } else { Warn 'D3 dump empty - Windows deferred the task to resume' }
    } else { Warn "$d3out never created - task did not run during standby" }

    Unregister-ScheduledTask -TaskName 'slu-kd-d3-mmio' -Confirm:$false -ErrorAction SilentlyContinue
    Say 'scheduled task removed'
}

# ================================================================ pack

Section 'PACK' 'Archive'

try { Stop-Transcript | Out-Null } catch {}

$zip = 'C:\slu-gpu-mmio.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
$items = Get-ChildItem $OutDir -File | Where-Object { $_.Name -match '^(F[0-9]|G1|mmio-)' }
if ($items) {
    Compress-Archive -Path $items.FullName -DestinationPath $zip -Force
    Say ('{0}  ({1:N0} bytes)' -f $zip, (Get-Item $zip).Length)
    $items | Sort-Object Name | ForEach-Object { Say ('  {0,10}  {1}' -f $_.Length, $_.Name) }
} else { Warn 'no round-3 files produced' }

Write-Host ''
Write-Host '  Copy C:\slu-gpu-mmio.zip to the Linux side (/tmp/slu-gpu-ws/win/).' -ForegroundColor Green
Write-Host '  Turn local kernel debug off when done:  bcdedit /debug off   (then reboot)' -ForegroundColor Green
Write-Host ''
