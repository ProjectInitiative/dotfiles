#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Captures a Windows Modern Standby (s0ix) SleepStudy report + nvpep/PDC/PEP ETW
  trace on Surface Laptop Ultra (N1X / MT8901) to compare against Linux s2idle
  (0.68 W raw on Linux vs 0.356 W on Windows).

.NOTES
  1. Unplug AC power before running.
  2. Run from an elevated PowerShell prompt:
       powershell -ExecutionPolicy Bypass -File .\capture-nvpep-sleepstudy.ps1
  3. Put the laptop to sleep (close lid) for 3-5 minutes, then wake it.
  4. Press Enter in this window when awake.
  5. Copy C:\slu-sleep-capture\ back to Linux for analysis.
#>

param(
    [string]$OutDir = "C:\slu-sleep-capture",
    [int]$SleepMinutes = 3
)

$ErrorActionPreference = "Continue"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$Stamp = Get-Date -Format "yyyyMMdd-HHmmss"

Write-Host "==> Saving nvpep registry parameters..."
reg export "HKLM\SYSTEM\CurrentControlSet\Services\nvpep" "$OutDir\nvpep-reg-$Stamp.reg" /y | Out-Null

Write-Host "==> Saving baseline battery / power info..."
powercfg /a > "$OutDir\powercfg-a-$Stamp.txt"
powercfg /requests > "$OutDir\powercfg-requests-$Stamp.txt"
powercfg /devicequery wake_armed > "$OutDir\wake-armed-$Stamp.txt"

$Etl = "$OutDir\pep-sleep-$Stamp.etl"
$SessionName = "SLU_NVPEP_SLEEP"

# Clean up any leftover session with the same name
logman stop $SessionName -ets 2>$null | Out-Null

Write-Host "==> Starting ETW trace ($SessionName) -> $Etl"
logman create trace $SessionName -ow -o $Etl -bs 1024 -nb 128 256 -ets | Out-Null

# Microsoft-Windows-Kernel-PEP (PEP / power-engine-plugin constraints & transitions)
logman update trace $SessionName -p "{5412704E-B2E1-4624-8FFD-55777B8F7373}" 0xFFFFFFFF 0xFF -ets | Out-Null
# Microsoft-Windows-Kernel-PDC (Modern Standby DRIPS / platform idle state phases)
logman update trace $SessionName -p "{A6BF0DEB-3659-40AD-9F81-E25AF62CE3C7}" 0xFFFFFFFF 0xFF -ets | Out-Null
# Microsoft-Windows-Kernel-Power (system/device power state transitions)
logman update trace $SessionName -p "{331C3B3A-2005-44C2-AC5E-77220C37D6B4}" 0xFFFFFFFF 0xFF -ets | Out-Null

# Discover and attach any NVIDIA / nvpep / WPP / MediaTek ETW providers dynamically
Write-Host "==> Querying registered NVIDIA/PEP ETW providers..."
$providers = logman query providers | Where-Object { $_ -match "nvpep|nvidia|mtk|pep|scmi|tinysys" }
$providers | Out-File "$OutDir\matched-providers-$Stamp.txt" -Encoding utf8
foreach ($line in $providers) {
    if ($line -match "(\{[0-9A-Fa-f-]{36}\})") {
        $guid = $matches[1]
        Write-Host "    + attaching $line"
        logman update trace $SessionName -p $guid 0xFFFFFFFF 0xFF -ets | Out-Null
    }
}

Write-Host ""
Write-Host "=================================================================="
Write-Host "  1. Make sure AC power is UNPLUGGED."
Write-Host "  2. Close the lid (or Start -> Sleep) for at least $SleepMinutes minutes."
Write-Host "  3. Wake the laptop, come back here, and press ENTER."
Write-Host "=================================================================="
Read-Host | Out-Null

Write-Host "==> Stopping ETW trace..."
logman stop $SessionName -ets | Out-Null

Write-Host "==> Generating SleepStudy HTML & XML reports..."
powercfg /sleepstudy /duration 1 /output "$OutDir\sleepstudy-$Stamp.html"
powercfg /sleepstudy /duration 1 /xml /output "$OutDir\sleepstudy-$Stamp.xml"

Write-Host "==> Exporting summarized ETW events (CSV) if tracerpt is available..."
if (Get-Command tracerpt -ErrorAction SilentlyContinue) {
    tracerpt $Etl -o "$OutDir\pep-sleep-$Stamp.csv" -of CSV -y | Out-Null
}

Write-Host ""
Write-Host "Done! Artifacts saved to: $OutDir"
Get-ChildItem $OutDir | Format-Table Name, Length, LastWriteTime -AutoSize
