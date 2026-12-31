param(
    [int]$DurationSec = 0,
    [int]$Fps = 60,
    [int]$BitrateMbps = 12,
    [int]$OutputIdx = 0,
    [switch]$NoHud,
    [switch]$UsbAdbOnly,
    [string]$OpenN3Dir = 'D:\OpenN3Display'
)

$ErrorActionPreference = 'Stop'

$adb = Join-Path $OpenN3Dir 'bin\adb.exe'
$sender = Join-Path $OpenN3Dir 'bin\n3_dxgi_nvenc.exe'
$rxLocal = Join-Path $OpenN3Dir '_internal\device\prebuilt\n3_video0_rx'
$rxManifest = Join-Path $OpenN3Dir '_internal\device\prebuilt\SHA256SUMS.txt'
$remoteDir = '/data/local/tmp/odji'
$remoteRx = "$remoteDir/n3_video0_rx"
$remoteLog = "$remoteDir/video0_rx.log"
$port = 5572
$portHex = '{0:X4}' -f $port
$rndisHost = '192.168.60.2'

function Write-Info([string]$msg) {
    Write-Host "[N3-Stream] $msg" -ForegroundColor Cyan
}

function Write-Warn([string]$msg) {
    Write-Host "[N3-Stream] $msg" -ForegroundColor Yellow
}

function Write-Err([string]$msg) {
    Write-Host "[N3-Stream] $msg" -ForegroundColor Red
}

function Invoke-AdbRaw([string[]]$adbArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $adb @adbArgs 2>&1 | ForEach-Object { "$_" }
        $ec = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [PSCustomObject]@{
        ExitCode = $ec
        Output   = ($out -join "`n").Trim()
    }
}

foreach ($req in @($adb, $sender, $rxLocal, $rxManifest)) {
    if (-not (Test-Path -LiteralPath $req)) {
        throw "Missing required file: $req"
    }
}

# 1. Verify local n3_video0_rx SHA-256 against manifest
$manifestLine = Get-Content -LiteralPath $rxManifest | Where-Object { $_ -match '\bn3_video0_rx$' } | Select-Object -First 1
if (-not $manifestLine) {
    throw "n3_video0_rx entry missing from $rxManifest"
}
$wantSha = (($manifestLine.Trim() -split '\s+')[0]).ToLower()
$localSha = (Get-FileHash -LiteralPath $rxLocal -Algorithm SHA256).Hash.ToLower()
if ($wantSha -ne $localSha) {
    throw "n3_video0_rx SHA-256 mismatch: local=$localSha manifest=$wantSha"
}
Write-Info "Receiver binary SHA-256 OK ($($wantSha.Substring(0,12)))"

# 2. Detect connected DJI Goggles N3 (e3t_zv300) with root ADB
$devRes = Invoke-AdbRaw @('devices', '-l')
if ($devRes.ExitCode -ne 0) {
    throw "adb devices failed: $($devRes.Output)"
}
$serial = ''
foreach ($line in ($devRes.Output -split "`r?`n")) {
    if ($line -match '^(\S+)\s+device\b.*product:e3t_zv300\b') {
        $serial = $Matches[1]
        break
    }
}
if (-not $serial) {
    throw "DJI Goggles N3 (product:e3t_zv300) not found on ADB.`n$($devRes.Output)"
}

$idRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'id; getprop ro.product.device; getprop dji.prop.external_version')
if ($idRes.ExitCode -ne 0 -or $idRes.Output -notmatch 'uid=0' -or $idRes.Output -notmatch 'e3t_zv300') {
    throw "Target $serial is not a rooted e3t_zv300:`n$($idRes.Output)"
}
$fwMatch = [regex]::Match($idRes.Output, '\b\d{2}\.\d{2}\.\d{2}\.?\d{2}\b')
$fwVer = if ($fwMatch.Success) { $fwMatch.Value } else { 'unknown' }
Write-Info "Connected: $serial (e3t_zv300, fw $fwVer, root ADB)"

$didModifyDevice = $false
$didForward = $false
$stockUiStopped = $false

try {
    # 3. Ensure scratch dir with system_data_file label and sync n3_video0_rx (zero /system or /vendor writes)
    $didModifyDevice = $true
    [void](Invoke-AdbRaw @('-s', $serial, 'shell', "mkdir -p $remoteDir && chcon -h u:object_r:system_data_file:s0 /data/local/tmp $remoteDir"))
    $remShaRes = Invoke-AdbRaw @('-s', $serial, 'shell', "sha256sum $remoteRx 2>/dev/null | cut -d' ' -f1")
    $remSha = if ($remShaRes.ExitCode -eq 0) { $remShaRes.Output.Trim().ToLower() } else { '' }
    if ($remSha -ne $wantSha) {
        Write-Info "Pushing n3_video0_rx to $remoteRx ..."
        $pushRes = Invoke-AdbRaw @('-s', $serial, 'push', $rxLocal, $remoteRx)
        if ($pushRes.ExitCode -ne 0) {
            throw "adb push failed: $($pushRes.Output)"
        }
        $chkRes = Invoke-AdbRaw @('-s', $serial, 'shell', "chmod 755 $remoteRx && chcon -h u:object_r:system_data_file:s0 $remoteRx && sha256sum $remoteRx")
        if ($chkRes.ExitCode -ne 0 -or $chkRes.Output.ToLower() -notmatch [regex]::Escape($wantSha)) {
            throw "Remote SHA-256 verification failed: $($chkRes.Output)"
        }
        Write-Info "Pushed and verified $remoteRx"
    } else {
        [void](Invoke-AdbRaw @('-s', $serial, 'shell', "chmod 755 $remoteRx && chcon -h u:object_r:system_data_file:s0 $remoteRx"))
        Write-Info "Remote receiver already up to date"
    }

    # 4. Stop any previous receiver instance
    [void](Invoke-AdbRaw @('-s', $serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
    $killDeadline = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $killDeadline) {
        $pg = Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')
        if (-not $pg.Output) { break }
        Start-Sleep -Milliseconds 150
    }
    $pgAfter = Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')
    if ($pgAfter.Output) {
        [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))
        Start-Sleep -Milliseconds 300
    }

    # 5. Stop stock DJI UI
    Write-Info 'Stopping stock DJI UI (setprop dji.glasses_service 0)...'
    $stockUiStopped = $true
    $stopRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'setprop dji.glasses_service 0; rm -f /data/local/tmp/odji/glasses_start')
    if ($stopRes.ExitCode -ne 0) {
        throw "setprop dji.glasses_service 0 failed: $($stopRes.Output)"
    }

    $stopped = $false
    $stopDeadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $stopDeadline) {
        $stRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'getprop init.svc.dji_glasses')
        $mbRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'grep -c 0x1c00 /proc/net/unix 2>/dev/null')
        $st = $stRes.Output.Trim()
        $mb = $mbRes.Output.Trim()
        if ($st -eq 'stopped' -and ($mb -eq '0' -or $mb -eq '')) {
            $stopped = $true
            break
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $stopped) {
        $diag = Invoke-AdbRaw @('-s', $serial, 'shell', 'getprop init.svc.dji_glasses; ps -A | grep -i glasses')
        throw "Timed out waiting for init.svc.dji_glasses=stopped.`n$($diag.Output)"
    }
    Write-Info 'Stock UI stopped cleanly'
    Start-Sleep -Seconds 1

    # 6. Launch n3_video0_rx on goggles
    $hudFlag = if ($NoHud) { '' } else { ' --hud' }
    $launchCmd = "nohup $remoteRx --port $port --width 1920 --height 1080 --nframes 8 --max-queued 3$hudFlag > $remoteLog 2>&1 </dev/null &"
    Write-Info "Launching receiver: $remoteRx$hudFlag"
    $goRes = Invoke-AdbRaw @('-s', $serial, 'shell', $launchCmd)
    if ($goRes.ExitCode -ne 0) {
        throw "Failed to launch receiver: $($goRes.Output)"
    }

    # 7. Wait for TCP 5572 LISTEN
    $listenOk = $false
    $listenStart = Get-Date
    $listenDeadline = $listenStart.AddSeconds(12)
    Write-Info "Waiting for port $port LISTEN..."
    while ((Get-Date) -lt $listenDeadline) {
        $tcpRes = Invoke-AdbRaw @('-s', $serial, 'shell', "grep -i ':$portHex .* 0A ' /proc/net/tcp /proc/net/tcp6 2>/dev/null")
        if ($tcpRes.ExitCode -eq 0 -and $tcpRes.Output) {
            $listenOk = $true
            break
        }
        if (((Get-Date) - $listenStart).TotalSeconds -ge 1.5) {
            $aliveRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')
            if (-not $aliveRes.Output) {
                $tailRes = Invoke-AdbRaw @('-s', $serial, 'shell', "tail -n 30 $remoteLog 2>&1")
                throw "n3_video0_rx exited before LISTEN:`n$($tailRes.Output)"
            }
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $listenOk) {
        $tailRes = Invoke-AdbRaw @('-s', $serial, 'shell', "tail -n 30 $remoteLog 2>&1")
        throw "Timed out waiting for port $port LISTEN.`n$($tailRes.Output)"
    }
    Write-Info "Receiver is listening on port $port"

    # 8. Select lowest-latency transport
    $targetHost = ''
    if (-not $UsbAdbOnly) {
        $pingOut = & ping.exe -n 1 -w 500 $rndisHost 2>&1
        if ($LASTEXITCODE -eq 0) {
            $targetHost = $rndisHost
            Write-Info "Transport: RNDIS ($targetHost`:$port)"
        } else {
            Write-Warn "RNDIS $rndisHost unreachable, falling back to USB ADB forward..."
        }
    }
    if (-not $targetHost) {
        $fwdRes = Invoke-AdbRaw @('-s', $serial, 'forward', "tcp:$port", "tcp:$port")
        if ($fwdRes.ExitCode -ne 0) {
            throw "adb forward failed: $($fwdRes.Output)"
        }
        $didForward = $true
        $targetHost = '127.0.0.1'
        Write-Info "Transport: USB ADB forward ($targetHost`:$port)"
    }

    # 9. Stream PC screen via native DXGI -> NVENC sender
    $bitrateBps = $BitrateMbps * 1000000
    $senderArgs = @(
        '--host', $targetHost,
        '--port', "$port",
        '--fps', "$Fps",
        '--max-fps', "$Fps",
        '--width', '1920',
        '--height', '1080',
        '--bitrate', "$bitrateBps",
        '--gop', '120',
        '--reconnect-sec', '10',
        '--output', "$OutputIdx"
    )
    if ($DurationSec -gt 0) {
        $senderArgs += @('--duration', "$DurationSec")
    }
    Write-Info "Starting NVENC stream ($Fps fps, $BitrateMbps Mbps, output $OutputIdx). Press Ctrl+C to stop and restore DJI UI."
    & $sender @senderArgs
    $senderExit = $LASTEXITCODE
    Write-Info "Sender exited with code $senderExit"
    if ($senderExit -ne 0) {
        throw "n3_dxgi_nvenc exited with code $senderExit"
    }
}
finally {
    if ($didModifyDevice) {
        Write-Info 'Cleaning up receiver and restoring stock DJI UI...'
        try {
            [void](Invoke-AdbRaw @('-s', $serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
            $endWait = (Get-Date).AddSeconds(2)
            while ((Get-Date) -lt $endWait) {
                $chk = Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')
                if (-not $chk.Output) { break }
                Start-Sleep -Milliseconds 150
            }
            $chk2 = Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')
            if ($chk2.Output) {
                [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))
                Start-Sleep -Milliseconds 200
            }
        } catch {
            Write-Warn "Receiver cleanup warning: $($_.Exception.Message)"
        }
        if ($didForward) {
            try { [void](Invoke-AdbRaw @('-s', $serial, 'forward', '--remove', "tcp:$port")) } catch {}
        }
        if ($stockUiStopped) {
            try {
                [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'setprop dji.glasses_service 1'))
                $uiDeadline = (Get-Date).AddSeconds(5)
                $uiState = ''
                while ((Get-Date) -lt $uiDeadline) {
                    $uiRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'getprop init.svc.dji_glasses')
                    $uiState = $uiRes.Output.Trim()
                    if ($uiState -eq 'running') { break }
                    Start-Sleep -Milliseconds 250
                }
                Write-Info "Stock UI status: init.svc.dji_glasses=$uiState"
            } catch {
                Write-Warn "Stock UI restore warning: $($_.Exception.Message)"
            }
        }
    }
}