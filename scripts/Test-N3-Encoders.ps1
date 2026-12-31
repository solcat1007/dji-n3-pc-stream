param(
    [string]$OpenN3Dir = 'D:\OpenN3Display'
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'N3StreamCommon.ps1')
Initialize-N3Types

$adb = Join-Path $OpenN3Dir 'bin\adb.exe'
$nativeSender = Join-Path $OpenN3Dir 'bin\n3_dxgi_nvenc.exe'
$ffmpegExe = Join-Path $OpenN3Dir 'bin\ffmpeg.exe'

Write-Host '=== GPU Adapters ===' -ForegroundColor Cyan
Get-CimInstance Win32_VideoController | Select-Object Name, DriverVersion, CurrentHorizontalResolution, CurrentVerticalResolution, CurrentRefreshRate | Format-Table -AutoSize

Write-Host '=== DXGI Desktop Outputs ===' -ForegroundColor Cyan
[N3DisplayHelper]::GetDesktopOutputs() | Format-Table OutputIndex, DeviceName, IsPrimary, AdapterName, @{N='VendorHex';E={'0x{0:X4}' -f $_.VendorId}}, @{N='Mode';E={"$($_.Width)x$($_.Height)@$($_.RefreshHz)Hz"}} -AutoSize

Write-Host '=== H.264 Encoder Probe (Priority Order) ===' -ForegroundColor Cyan
$probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe
foreach ($k in $probe.Details.Keys) {
    $status = if ($probe.Available -contains $k) { '[OK]  ' } else { '[SKIP]' }
    $color = if ($probe.Available -contains $k) { 'Green' } else { 'DarkGray' }
    Write-Host ("  {0} {1,-12} : {2}" -f $status, $k, $probe.Details[$k]) -ForegroundColor $color
}
Write-Host ""
Write-Host "Recommended (-Encoder auto): $($probe.Selected)" -ForegroundColor Yellow

Write-Host ''
Write-Host '=== DJI Goggles N3 Readiness ===' -ForegroundColor Cyan
if (Test-Path -LiteralPath $adb) {
    try {
        $dev = Find-N3Device -AdbExe $adb
        Write-Host "  [OK]   ADB Root connected: e3t_zv300 (fw $($dev.Firmware))" -ForegroundColor Green
    } catch {
        Write-Host "  [WARN] $($_.Exception.Message -split "`n" | Select-Object -First 1)" -ForegroundColor Yellow
    }
} else {
    Write-Host "  [WARN] adb.exe not found at $adb" -ForegroundColor Yellow
}

& ping.exe -n 1 -w 500 192.168.60.2 >$null 2>&1
if ($LASTEXITCODE -eq 0) {
    Write-Host '  [OK]   RNDIS reachable: 192.168.60.2' -ForegroundColor Green
} else {
    Write-Host '  [INFO] RNDIS 192.168.60.2 not reachable (scripts will fall back to USB ADB forward)' -ForegroundColor DarkGray
}
