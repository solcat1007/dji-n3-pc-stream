param(
    [ValidateSet('auto', 'dxgi-nvenc', 'd3d11-nvenc', 'qsv-zc', 'amf-d3d11', 'cpu-x264')]
    [string]$Encoder = 'auto',
    [ValidateSet('ultra', 'balanced', 'quality')]
    [string]$LatencyMode = 'balanced',
    [ValidateSet('internal', 'clone', 'extend', 'external')]
    [string]$ProjectionMode = 'internal',
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [int]$Width = 1920,
    [int]$Height = 1080,
    [int]$Fps = 60,
    [int]$BitrateMbps = 12,
    [int]$OutputIdx = 0,
    [int]$DurationSec = 0,
    [switch]$NoHud,
    [switch]$UsbAdbOnly
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'N3StreamCommon.ps1')
Initialize-N3Types

$profile = Get-N3LatencyProfile -LatencyMode $LatencyMode
$effectiveNoHud = $NoHud -or $profile.ForceNoHud

$adb = Join-Path $OpenN3Dir 'bin\adb.exe'
$nativeSender = Join-Path $OpenN3Dir 'bin\n3_dxgi_nvenc.exe'
$ffmpegExe = Join-Path $OpenN3Dir 'bin\ffmpeg.exe'
$rxLocal = Join-Path $OpenN3Dir '_internal\device\prebuilt\n3_video0_rx'
$rxManifest = Join-Path $OpenN3Dir '_internal\device\prebuilt\SHA256SUMS.txt'
$remoteDir = '/data/local/tmp/odji'
$remoteRx = "$remoteDir/n3_video0_rx"
$remoteLog = "$remoteDir/video0_rx.log"
$port = 5572
$rndisHost = '192.168.60.2'

function Write-Info([string]$msg) { Write-Host "[N3-Stream] $msg" -ForegroundColor Cyan }

foreach ($req in @($adb, $rxLocal, $rxManifest)) {
    if (-not (Test-Path -LiteralPath $req)) {
        throw "Missing required file: $req"
    }
}

# 1. Detect / validate encoder
if ($Encoder -eq 'auto') {
    $probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe -First
    if (-not $probe.Selected) {
        throw "No usable H.264 encoder found. Details: $($probe.Details | ConvertTo-Json -Compress)"
    }
    $selectedEncoder = $probe.Selected
    Write-Info "Auto-selected encoder: $selectedEncoder (latency=$LatencyMode, max-queued=$($profile.MaxQueued), nframes=$($profile.NFrames))"
} else {
    $probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe -Only $Encoder
    if (-not $probe.Selected) {
        throw "Requested encoder '$Encoder' is unavailable: $($probe.Details[$Encoder])"
    }
    $selectedEncoder = $Encoder
    Write-Info "Using encoder: $selectedEncoder (latency=$LatencyMode, max-queued=$($profile.MaxQueued), nframes=$($profile.NFrames))"
}

# 2. Configure projection mode & inspect target DXGI output
$outputIdxSpecified = $PSBoundParameters.ContainsKey('OutputIdx')
$didSwitchProjection = $false
$extWatchdog = $null
$targetOut = $null

try {
    if ($ProjectionMode -ne 'internal') {
        $didSwitchProjection = $true
        if ($ProjectionMode -eq 'external') {
            $extWatchdog = Start-N3ExternalWatchdog -ParentPid $PID
            Write-Info 'External mode safety watchdog active (auto-restores laptop screen on unexpected exit)'
        }
        Write-Info "Switching Windows projection mode to /$ProjectionMode..."
        $proj = Set-N3ProjectionMode -Mode $ProjectionMode -Width $Width -Height $Height -Fps $Fps
        $targetOut = $proj.Output
        if (-not $outputIdxSpecified) {
            $OutputIdx = $targetOut.OutputIndex
        }
    }

    $outs = [N3DisplayHelper]::GetDesktopOutputs()
    if (-not $targetOut -or $outputIdxSpecified) {
        $targetOut = $outs | Where-Object { $_.OutputIndex -eq $OutputIdx } | Select-Object -First 1
    }
    if (-not $targetOut) {
        throw "Display output index $OutputIdx not found. Available: $(($outs | ForEach-Object { "$($_.OutputIndex)=$($_.DeviceName)" }) -join ', ')"
    }
    Write-Info "Target display (mode=$ProjectionMode): output=$OutputIdx ($($targetOut.DeviceName), $($targetOut.AdapterName), $($targetOut.Width)x$($targetOut.Height)@$($targetOut.RefreshHz)Hz)"

    # 3. Connect to DJI Goggles N3
    $dev = Find-N3Device -AdbExe $adb
    $serial = $dev.Serial
    Write-Info "Connected: $serial (e3t_zv300, fw $($dev.Firmware), root ADB)"

    $didModifyDevice = $false
    $didForward = $false
    $stockUiStopped = $false

    try {
        $didModifyDevice = $true
        $sha12 = Sync-N3Receiver -AdbExe $adb -Serial $serial -RxLocal $rxLocal -RxManifest $rxManifest -RemoteDir $remoteDir -RemoteRx $remoteRx
        Write-Info "Receiver binary SHA-256 OK ($sha12)"

        Write-Info 'Stopping stock DJI UI (setprop dji.glasses_service 0)...'
        $stockUiStopped = $true
        Stop-N3StockUi -AdbExe $adb -Serial $serial
        Write-Info 'Stock UI stopped cleanly'

        Write-Info "Launching receiver: $remoteRx (${Width}x${Height}, nframes=$($profile.NFrames), max-queued=$($profile.MaxQueued), noHud=$effectiveNoHud)"
        Start-N3Receiver -AdbExe $adb -Serial $serial -RemoteRx $remoteRx -RemoteLog $remoteLog -Port $port -Width $Width -Height $Height -NFrames $profile.NFrames -MaxQueued $profile.MaxQueued -ReconnectGraceMs 12000 -NoHud:$effectiveNoHud
        Write-Info "Receiver is listening on port $port"

        $tr = Resolve-N3Transport -AdbExe $adb -Serial $serial -RndisHost $rndisHost -Port $port -UsbAdbOnly:$UsbAdbOnly
        $didForward = $tr.DidForward
        Write-Info "Transport: $($tr.Label) ($($tr.Host):$port)"

        if ($selectedEncoder -eq 'dxgi-nvenc') {
            $bitrateBps = $BitrateMbps * 1000000
            $senderArgs = @(
                '--host', $tr.Host,
                '--port', "$port",
                '--fps', "$Fps",
                '--max-fps', "$Fps",
                '--width', "$Width",
                '--height', "$Height",
                '--bitrate', "$bitrateBps",
                '--gop', '120',
                '--idr-refresh-sec', "$($profile.IdrRefreshSec)",
                '--reconnect-sec', '10',
                '--output', "$OutputIdx"
            )
            if ($DurationSec -gt 0) {
                $senderArgs += @('--duration', "$DurationSec")
            }
            Write-Info "Starting dxgi-nvenc stream (${Width}x${Height}@${Fps}fps, ${BitrateMbps}Mbps, idrRefresh=$($profile.IdrRefreshSec)s). Press Ctrl+C to stop."
            & $nativeSender @senderArgs
            $ec = $LASTEXITCODE
            Write-Info "Sender exited with code $ec"
            if ($ec -ne 0) { throw "n3_dxgi_nvenc exited with code $ec" }
        } else {
            $ffArgs = Build-N3FfmpegArgs -Mode $selectedEncoder -OutputIdx $OutputIdx -AdapterVendorId $targetOut.VendorId -Width $Width -Height $Height -Fps $Fps -BitrateMbps $BitrateMbps -Gop 120 -VbvDivisor $profile.VbvDivisor
            Write-Info "Starting $selectedEncoder stream (${Width}x${Height}@${Fps}fps, ${BitrateMbps}Mbps, vbvDiv=$($profile.VbvDivisor)). Press Ctrl+C to stop."
            $streamer = New-Object N3FfmpegStreamer($ffmpegExe, $ffArgs, $tr.Host, $port)
            try {
                $ec = $streamer.Run($DurationSec, $true)
                if ($ec -ne 0) {
                    throw "$selectedEncoder streamer failed (code $ec): $($streamer.LastError)"
                }
            } finally {
                $streamer.Dispose()
            }
        }
    } finally {
        if ($didModifyDevice) {
            Write-Info 'Cleaning up receiver and restoring stock DJI UI...'
            $ui = Stop-N3ReceiverAndRestoreUi -AdbExe $adb -Serial $serial -Port $port -DidForward $didForward -RestoreUi $stockUiStopped
            if ($ui) {
                Write-Info "Stock UI status: init.svc.dji_glasses=$ui"
            }
        }
    }
} finally {
    if ($extWatchdog) {
        Stop-N3ExternalWatchdog -Watchdog $extWatchdog
    }
    if ($didSwitchProjection) {
        Write-Info 'Restoring laptop to single-screen mode (DisplaySwitch /internal)...'
        try { & DisplaySwitch.exe /internal } catch {}
    }
}
