# Collect local NVIDIA ARM64 KMD (nvlddmkm.sys) and NPU/DLA driver inventory
# from Windows on Surface Laptop Ultra (N1X) for omacom/omarchy-pkgs#2396.
#
# Run in an elevated PowerShell prompt on Windows:
#   Set-ExecutionPolicy -Scope Process Bypass
#   .\capture-n1x-npu-firmware.ps1
#
# IMPORTANT: Do NOT commit nvlddmkm.sys or extracted sroot-*.bin firmware to git.
# Copy C:\npu-firmware-capture\ to a local untracked directory on Linux
# (e.g. ~/development/n1x-npu-local/).

$ErrorActionPreference = "Stop"

$PinnedKmdSha256 = "73b3187cdf84c0306df78595e49626d096e84dfc1e6356543db57b145007f987"
$OutDir = "C:\npu-firmware-capture"
$ManifestPath = Join-Path $OutDir "manifest.txt"

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$lines = New-Object System.Collections.Generic.List[string]
function Log([string]$msg) {
    Write-Host $msg
    $lines.Add($msg)
}

Log "=== N1X NPU / KMD Capture ($(Get-Date -Format o)) ==="
Log "Pinned 617.42 nvlddmkm.sys SHA256 (omarchy-pkgs#2396): $PinnedKmdSha256"
Log ""

$candidates = @()
$driverStore = "C:\Windows\System32\DriverStore\FileRepository"
if (Test-Path $driverStore) {
    $candidates += Get-ChildItem -Path $driverStore -Recurse -Filter "nvlddmkm.sys" -ErrorAction SilentlyContinue
}
$activeKmd = "C:\Windows\System32\drivers\nvlddmkm.sys"
if (Test-Path $activeKmd) {
    $candidates += Get-Item $activeKmd
}

if ($candidates.Count -eq 0) {
    Log "ERROR: No nvlddmkm.sys found under DriverStore or System32\drivers."
    $lines | Set-Content -Path $ManifestPath -Encoding UTF8
    exit 1
}

$matchedPinned = $null
$seenHashes = @{}

Log "=== nvlddmkm.sys candidates ==="
foreach ($f in $candidates) {
    $hash = (Get-FileHash -Path $f.FullName -Algorithm SHA256).Hash.ToLower()
    $ver = $f.VersionInfo.FileVersion
    $prodVer = $f.VersionInfo.ProductVersion
    $tag = if ($hash -eq $PinnedKmdSha256) { " [MATCHES PR #2396 617.42]" } else { "" }
    Log "$($f.FullName)"
    Log "  Size: $($f.Length) bytes | FileVersion: $ver | ProductVersion: $prodVer"
    Log "  SHA256: $hash$tag"

    if (-not $seenHashes.ContainsKey($hash)) {
        $seenHashes[$hash] = $f
        $destName = "nvlddmkm-$($hash.Substring(0, 12)).sys"
        $dest = Join-Path $OutDir $destName
        Copy-Item -Path $f.FullName -Destination $dest -Force
        Log "  -> Copied to $dest"
    }

    if ($hash -eq $PinnedKmdSha256) {
        $matchedPinned = $f
    }
}

Log ""
Log "=== DLA / NPU / SROOT files in DriverStore ==="
$dlaHits = Get-ChildItem -Path $driverStore -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match "(dla|npu|sroot|t254|nvdla)" }
foreach ($d in $dlaHits) {
    if (-not $d.PSIsContainer) {
        $h = (Get-FileHash -Path $d.FullName -Algorithm SHA256).Hash.ToLower()
        Log "$($d.FullName) ($($d.Length) bytes) SHA256=$h"
    }
}

Log ""
Log "=== Installed NVIDIA Display / NPU PnP Devices ==="
Get-PnpDevice -ErrorAction SilentlyContinue |
    Where-Object { $_.FriendlyName -match "NVIDIA|DLA|NPU" -or $_.InstanceId -match "NVDA200A|NVDA2042" } |
    Format-Table -AutoSize Status, Class, FriendlyName, InstanceId |
    Out-String | ForEach-Object { Log $_.TrimEnd() }

$lines | Set-Content -Path $ManifestPath -Encoding UTF8

Write-Host ""
if ($matchedPinned) {
    Write-Host "SUCCESS: Found exact PR #2396 617.42 nvlddmkm.sys!" -ForegroundColor Green
} else {
    Write-Host "NOTE: Installed nvlddmkm.sys hash did not match pinned 617.42 ($PinnedKmdSha256)." -ForegroundColor Yellow
    Write-Host "      All unique nvlddmkm.sys versions were copied to $OutDir for inspection." -ForegroundColor Yellow
}
Write-Host "Manifest written to: $ManifestPath"
Write-Host "Next on Linux (do NOT commit binaries to git):"
Write-Host "  mkdir -p ~/development/n1x-npu-local"
Write-Host "  # copy $OutDir\* into ~/development/n1x-npu-local/"
