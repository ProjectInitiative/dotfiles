<#
  Surface Laptop Ultra - Windows GPU-rail ROUND 4: find the nvpep offset base + D3

  Round 3 established:  !dd <addr> L<dwords>  reads physical memory (plain dd does not).
  It also established that the two nvpep registry offsets (0x12FC00, 0x12FF00) do NOT
  resolve against either known base - all four candidates returned
  "Physical memory read failed".

  So this round:
    H1  maps which 64 KiB pages in 0x1C000000..0x1D000000 are readable at all
        (256 probes, 1 dword each) - so we can see where the SSPM aperture really is.
    H2  deep dumps the two windows we CAN read (SCPSYS + SSPM) to decode the structure.
    H3  time-series sampler across a lid close (the scheduled-task approach was deferred
        by Windows twice; a sampler that keeps waking the CPU should survive it).

  Run from an ELEVATED PowerShell:
      powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\KyleP\Downloads\slu-gpu-probe.ps1

  Flags: -SkipD3  (skip the lid-close sampler)
         -SkipMap (skip the 256-probe readability map)

  Read-only. Writes into C:\slu-gpu\ and packs C:\slu-gpu-probe.zip.
#>

[CmdletBinding()]
param(
    [string]$OutDir = 'C:\slu-gpu',
    [switch]$SkipD3,
    [switch]$SkipMap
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

$transcript = Join-Path $OutDir 'probe-transcript.txt'
try { Start-Transcript -Path $transcript -Force | Out-Null } catch { Warn 'Start-Transcript failed' }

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
if (-not $Kd) { Bad 'kdARM64.exe not found - aborting.'; exit 1 }
Say "kd: $Kd"

$probe = (& $Kd -kl -c '.echo ATTACH_OK; q' 2>&1) -join "`n"
if ($probe -notmatch 'ATTACH_OK') {
    Bad 'kd -kl did not attach. Is local kernel debug still on? (bcdedit /debug on + reboot)'
    exit 1
}
Say 'kd -kl attach: OK'

# ---------------------------------------------------------------- helpers

function Invoke-Kd([string]$CmdLine, [string]$OutFile, [switch]$Quiet) {
    $path = Join-Path $OutDir $OutFile
    Say ('kd -kl -c "<{0} chars>" -> {1}' -f $CmdLine.Length, $OutFile)
    & $Kd -kl -c ($CmdLine + '; q') 2>&1 | Out-File -FilePath $path -Encoding utf8 -Width 4096
    $len = (Get-Item $path).Length
    Say ('wrote {0} ({1} bytes)' -f $path, $len)
    if (-not $Quiet) {
        Get-Content $path | Where-Object { $_ -match '^#?[0-9a-f]{8}' } |
            Select-Object -First 40 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    }
}

function DdCmds([uint64]$start, [int]$bytes) {
    $cmds = @()
    for ($o = 0; $o -lt $bytes; $o += 0x80) { $cmds += ('!dd 0x{0:X}' -f ($start + [uint64]$o)) }
    return ($cmds -join '; ')
}

# ================================================================ H1. readability map

Section 'H1' 'Readable-page map: 0x1C000000..0x1D000000 at 0x10000 stride (256 probes, chunked)'

if ($SkipMap) {
    Warn 'skipped (-SkipMap)'
} else {
    # kd's -c buffer is ~4096 chars: 256 probes x ~18 chars = 4.8k -> truncates and hangs.
    # Chunk into 32 probes (~600 chars) per kd invocation, one line of progress each.
    $ChunkSize = 32
    $all = @()
    for ($a = 0x1C000000; $a -lt 0x1D000000; $a += 0x10000) { $all += [uint64]$a }
    $mapPath = Join-Path $OutDir 'H1-readmap.txt'
    if (Test-Path $mapPath) { Remove-Item $mapPath -Force }

    $chunkNo = 0
    $total   = [Math]::Ceiling($all.Count / $ChunkSize)
    for ($i = 0; $i -lt $all.Count; $i += $ChunkSize) {
        $chunkNo++
        $slice = $all[$i..([Math]::Min($i + $ChunkSize - 1, $all.Count - 1))]
        $cmds = ($slice | ForEach-Object { '!dd 0x{0:X} L1' -f $_ }) -join '; '
        Say ('chunk {0}/{1}: 0x{2:X}..0x{3:X} ({4} probes, {5} chars)' -f $chunkNo, $total, $slice[0], $slice[-1], $slice.Count, $cmds.Length)
        & $Kd -kl -c ($cmds + '; q') 2>&1 |
            Where-Object { $_ -match '^#[0-9a-f]+ ' -or $_ -match 'Physical memory read at [0-9a-f]+ failed' } |
            Out-File -FilePath $mapPath -Encoding utf8 -Append
        Say ('  -> {0} bytes so far' -f (Get-Item $mapPath).Length)
    }

    $ok = @(); $bad = @()
    foreach ($line in Get-Content $mapPath) {
        if ($line -match '^#([0-9a-f]+)\s+') {
            $ok += [Convert]::ToUInt64($Matches[1], 16)
        } elseif ($line -match 'Physical memory read at ([0-9a-f]+) failed') {
            $bad += [Convert]::ToUInt64($Matches[1], 16)
        }
    }
    Say ('readable: {0}   unreadable: {1}' -f $ok.Count, $bad.Count)

    # collapse readable probes into contiguous runs
    $runs = @()
    if ($ok.Count) {
        $sorted = @($ok | Sort-Object -Unique)
        $start = $sorted[0]; $prev = $sorted[0]
        if ($sorted.Count -gt 1) {
            foreach ($a in $sorted[1..($sorted.Count - 1)]) {
                if ($a -ne $prev + 0x10000) {
                    $runs += ('0x{0:X8}..0x{1:X8}' -f $start, ($prev + 0xFFFF))
                    $start = $a
                }
                $prev = $a
            }
        }
        $runs += ('0x{0:X8}..0x{1:X8}' -f $start, ($prev + 0xFFFF))
    }
    $summary = @()
    $summary += ('readable probes: {0}' -f $ok.Count)
    $summary += ('unreadable probes: {0}' -f $bad.Count)
    $summary += 'readable runs:'
    $summary += ($runs | ForEach-Object { '  ' + $_ })
    $summary | Out-File -FilePath (Join-Path $OutDir 'H1-readmap-summary.txt') -Encoding utf8
    $runs | ForEach-Object { Say ('  readable {0}' -f $_) }
}

# ================================================================ H2. deep dumps

Section 'H2' 'Deep dumps of the two readable windows'

# SCPSYS 0x1C87B000 - 0x1000 bytes
Invoke-Kd '!dd 0x1C87B000 L0x400' 'H2-scpsys-1c87b000.txt' -Quiet

# SSPM 0x1C8B0000 - 0x4000 bytes (16 KiB: enough to see the record layout)
Invoke-Kd '!dd 0x1C8B0000 L0x1000' 'H2-sspm-head.txt' -Quiet

# the two other pages the round-3 sweep found populated
Invoke-Kd '!dd 0x1C8B1000 L0x400; !dd 0x1C8C0000 L0x400' 'H2-sspm-1c8b1000-1c8c0000.txt' -Quiet

# ================================================================ H3. D3 time-series sampler

Section 'H3' 'D3 time-series sampler across a lid close'

if ($SkipD3) {
    Warn 'skipped (-SkipD3)'
} else {
    $sampleCmd = '!dd 0x1C87B000 L0x40; !dd 0x1C8B0000 L0x40; !dd 0x1C9DFC00 L1; !dd 0x1C9DFF00 L1; !dd 0x1C9AAC00 L1; !dd 0x1C9AAF00 L1'
    $sampler   = Join-Path $OutDir 'd3-sampler.ps1'
    $series    = Join-Path $OutDir 'H3-d3-series.txt'
    $body = @"
`$kd = '$Kd'
`$out = '$series'
1..12 | ForEach-Object {
    `$stamp = (Get-Date).ToString('HH:mm:ss')
    "===== sample `$_ at `$stamp =====" | Out-File -FilePath `$out -Encoding utf8 -Append
    & `$kd -kl -c "$sampleCmd; q" 2>&1 |
        Where-Object { `$_ -match '^#?[0-9a-f]{8}' -or `$_ -match 'failed' } |
        Out-File -FilePath `$out -Encoding utf8 -Append
    Start-Sleep -Seconds 5
}
"@
    Set-Content -Path $sampler -Value $body -Encoding utf8
    Say "wrote $sampler"
    if (Test-Path $series) { Remove-Item $series -Force }

    $proc = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $sampler) `
        -WindowStyle Hidden -PassThru
    Say ("sampler running (pid {0}), 12 samples ~ 2 minutes" -f $proc.Id)

    Write-Host ''
    Write-Host '  >>> CLOSE THE LID NOW. Wait ~90 s, reopen, then press Enter.' -ForegroundColor Green
    [void](Read-Host '  Press Enter once you have reopened the lid')

    Start-Sleep -Seconds 3
    if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
    Say 'sampler stopped'

    if (Test-Path $series) {
        $len = (Get-Item $series).Length
        Say ('{0} = {1} bytes' -f $series, $len)
        $samples = (Select-String -Path $series -Pattern '^===== sample' -ErrorAction SilentlyContinue).Count
        Say ("samples captured: $samples")
    } else { Warn 'no series file produced' }
}

# ================================================================ pack

Section 'PACK' 'Archive'

try { Stop-Transcript | Out-Null } catch {}

$zip = 'C:\slu-gpu-probe.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
$items = Get-ChildItem $OutDir -File | Where-Object { $_.Name -match '^(H[0-9]|probe-)' }
if ($items) {
    Compress-Archive -Path $items.FullName -DestinationPath $zip -Force
    Say ('{0}  ({1:N0} bytes)' -f $zip, (Get-Item $zip).Length)
    $items | Sort-Object Name | ForEach-Object { Say ('  {0,10}  {1}' -f $_.Length, $_.Name) }
} else { Warn 'no round-4 files produced' }

Write-Host ''
Write-Host '  Copy C:\slu-gpu-probe.zip to the Linux side (/tmp/slu-gpu-ws/win/).' -ForegroundColor Green
Write-Host '  Turn local kernel debug off when done:  bcdedit /debug off   (then reboot)' -ForegroundColor Green
Write-Host ''
