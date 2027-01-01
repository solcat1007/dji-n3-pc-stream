param(
    [ValidateSet('auto', 'dxgi-nvenc', 'd3d11-nvenc', 'qsv-zc', 'amf-d3d11', 'cpu-x264')]
    [string]$Encoder = 'auto',
    [ValidateSet('ultra', 'balanced', 'quality')]
    [string]$LatencyMode = 'ultra',
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [int]$Width = 1920,
    [int]$Height = 1080,
    [int]$Fps = 60,
    [int]$BitrateMbps = 12,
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
$headless = ($DurationSec -gt 0)

function Write-Info([string]$msg) { Write-Host "[N3-Privacy] $msg" -ForegroundColor Cyan }

function Show-ErrBox([string]$msg) {
    Write-Host "[N3-Privacy] ERROR: $msg" -ForegroundColor Red
    if (-not $headless) {
        [void][System.Windows.Forms.MessageBox]::Show(
            $msg,
            'N3 防窥投屏启动失败',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
    }
}

$didExtend = $false
$didModifyDevice = $false
$didForward = $false
$stockUiStopped = $false
$senderProc = $null
$ffStreamer = $null
$serial = ''

try {
    foreach ($req in @($adb, $rxLocal, $rxManifest)) {
        if (-not (Test-Path -LiteralPath $req)) {
            throw "找不到必需文件：$req"
        }
    }

    # 1. Detect / validate encoder
    if ($Encoder -eq 'auto') {
        $probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe -First
        if (-not $probe.Selected) {
            throw "未找到可用的 H.264 编码器：$($probe.Details | ConvertTo-Json -Compress)"
        }
        $selectedEncoder = $probe.Selected
    } else {
        $probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe -Only $Encoder
        if (-not $probe.Selected) {
            throw "指定的编码器 '$Encoder' 当前不可用：$($probe.Details[$Encoder])"
        }
        $selectedEncoder = $Encoder
    }
    Write-Info "Selected encoder: $selectedEncoder (latency=$LatencyMode, max-queued=$($profile.MaxQueued), nframes=$($profile.NFrames))"

    # 2. Switch Windows to Extend mode and locate virtual secondary display
    Write-Info 'Enabling Extend mode for virtual display...'
    $didExtend = $true
    & DisplaySwitch.exe /extend
    $virtualOut = $null
    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        $outs = [N3DisplayHelper]::GetDesktopOutputs()
        $secondary = $outs | Where-Object { -not $_.IsPrimary }
        if ($secondary) {
            $pick = $secondary | Where-Object { $_.Width -eq $Width -and $_.Height -eq $Height } | Select-Object -First 1
            if (-not $pick) { $pick = $secondary | Select-Object -First 1 }
            $virtualOut = $pick
            break
        }
        Start-Sleep -Milliseconds 400
    }
    if (-not $virtualOut) {
        throw '未检测到扩展虚拟副屏，请确认设备管理器中的 Virtual Display Driver 状态为正常。'
    }

    if ($virtualOut.Width -ne $Width -or $virtualOut.Height -ne $Height -or $virtualOut.RefreshHz -ne $Fps) {
        Write-Info "Setting $($virtualOut.DeviceName) to ${Width}x${Height}@${Fps}Hz..."
        $rcMode = [N3DisplayHelper]::SetResolution($virtualOut.DeviceName, $Width, $Height, $Fps)
        Start-Sleep -Milliseconds 800
        $outs2 = [N3DisplayHelper]::GetDesktopOutputs()
        $refreshed = $outs2 | Where-Object { $_.DeviceName -eq $virtualOut.DeviceName } | Select-Object -First 1
        if ($refreshed) { $virtualOut = $refreshed }
        Write-Info "Mode change ret=$rcMode -> $($virtualOut.Width)x$($virtualOut.Height)@$($virtualOut.RefreshHz)Hz"
    }
    Write-Info "Selected virtual output=$($virtualOut.OutputIndex) ($($virtualOut.DeviceName), $($virtualOut.AdapterName), $($virtualOut.Width)x$($virtualOut.Height)@$($virtualOut.RefreshHz)Hz)"

    # 3. Connect to N3
    $dev = Find-N3Device -AdbExe $adb
    $serial = $dev.Serial
    Write-Info "Connected: $serial (e3t_zv300, fw $($dev.Firmware), root ADB)"

    # 4. Sync receiver (zero /system or /vendor writes)
    $didModifyDevice = $true
    $sha12 = Sync-N3Receiver -AdbExe $adb -Serial $serial -RxLocal $rxLocal -RxManifest $rxManifest -RemoteDir $remoteDir -RemoteRx $remoteRx
    Write-Info "Receiver binary SHA-256 OK ($sha12)"

    # 5. Stop stock UI & start low-latency receiver
    Write-Info 'Stopping stock DJI UI...'
    $stockUiStopped = $true
    Stop-N3StockUi -AdbExe $adb -Serial $serial
    Start-N3Receiver -AdbExe $adb -Serial $serial -RemoteRx $remoteRx -RemoteLog $remoteLog -Port $port -Width $Width -Height $Height -NFrames $profile.NFrames -MaxQueued $profile.MaxQueued -NoHud:$effectiveNoHud

    # 6. Transport selection
    $tr = Resolve-N3Transport -AdbExe $adb -Serial $serial -RndisHost $rndisHost -Port $port -UsbAdbOnly:$UsbAdbOnly
    $didForward = $tr.DidForward
    Write-Info "Transport: $($tr.Label) ($($tr.Host):$port)"

    # 7. Headless smoke test path
    if ($headless) {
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
                '--output', "$($virtualOut.OutputIndex)",
                '--duration', "$DurationSec"
            )
            Write-Info "Smoke test: dxgi-nvenc for ${DurationSec}s on output $($virtualOut.OutputIndex)..."
            & $nativeSender @senderArgs
            $ec = $LASTEXITCODE
            Write-Info "Sender exited with code $ec"
            if ($ec -ne 0) { throw "n3_dxgi_nvenc exited with code $ec" }
        } else {
            $ffArgs = Build-N3FfmpegArgs -Mode $selectedEncoder -OutputIdx $virtualOut.OutputIndex -AdapterVendorId $virtualOut.VendorId -Width $Width -Height $Height -Fps $Fps -BitrateMbps $BitrateMbps -Gop 120 -VbvDivisor $profile.VbvDivisor
            Write-Info "Smoke test: $selectedEncoder for ${DurationSec}s on output $($virtualOut.OutputIndex)..."
            $ffStreamer = New-Object N3FfmpegStreamer($ffmpegExe, $ffArgs, $tr.Host, $port)
            $ec = $ffStreamer.Run($DurationSec, $true)
            if ($ec -ne 0) { throw "$selectedEncoder streamer failed (code $ec): $($ffStreamer.LastError)" }
        }
        return
    }

    # 8. Start background sender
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
            '--output', "$($virtualOut.OutputIndex)"
        )
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $nativeSender
        $psi.Arguments = ($senderArgs -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $senderProc = [System.Diagnostics.Process]::Start($psi)
    } else {
        $ffArgs = Build-N3FfmpegArgs -Mode $selectedEncoder -OutputIdx $virtualOut.OutputIndex -AdapterVendorId $virtualOut.VendorId -Width $Width -Height $Height -Fps $Fps -BitrateMbps $BitrateMbps -Gop 120 -VbvDivisor $profile.VbvDivisor
        $ffStreamer = New-Object N3FfmpegStreamer($ffmpegExe, $ffArgs, $tr.Host, $port)
        $ffStreamer.StartBackground()
    }

    # 9. Fullscreen privacy overlay on primary physical screen ONLY
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $priBounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds

    $blackForm = New-Object System.Windows.Forms.Form
    $blackForm.Text = 'N3 防窥投屏'
    $blackForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $blackForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $blackForm.Bounds = $priBounds
    $blackForm.BackColor = [System.Drawing.Color]::FromArgb(11, 13, 17)
    $blackForm.TopMost = $true
    $blackForm.KeyPreview = $true
    $blackForm.ShowInTaskbar = $true

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Size = New-Object System.Drawing.Size(780, 320)
    $panel.Location = New-Object System.Drawing.Point(
        [int](($priBounds.Width - 780) / 2),
        [int](($priBounds.Height - 320) / 2)
    )
    $panel.BackColor = [System.Drawing.Color]::Transparent

    $statusLbl = New-Object System.Windows.Forms.Label
    $statusLbl.Text = '●  正在投屏至 DJI Goggles N3'
    $statusLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 24, [System.Drawing.FontStyle]::Bold)
    $statusLbl.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
    $statusLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $statusLbl.Location = New-Object System.Drawing.Point(0, 10)
    $statusLbl.Size = New-Object System.Drawing.Size(780, 56)

    $infoLbl = New-Object System.Windows.Forms.Label
    $infoLbl.Text = "虚拟副屏 ${Width}×${Height}  ·  $Fps fps  ·  $BitrateMbps Mbps  ·  $selectedEncoder  ·  $LatencyMode  ·  $($tr.Label)"
    $infoLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11.5)
    $infoLbl.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
    $infoLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $infoLbl.Location = New-Object System.Drawing.Point(0, 74)
    $infoLbl.Size = New-Object System.Drawing.Size(780, 32)

    $liveStatLbl = New-Object System.Windows.Forms.Label
    $liveStatLbl.Text = "队列上限: $($profile.MaxQueued) 帧  ·  解码池: $($profile.NFrames) 帧  ·  单次合包直发已启用"
    $liveStatLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $liveStatLbl.ForeColor = [System.Drawing.Color]::FromArgb(120, 160, 220)
    $liveStatLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $liveStatLbl.Location = New-Object System.Drawing.Point(0, 108)
    $liveStatLbl.Size = New-Object System.Drawing.Size(780, 24)

    $tipLbl = New-Object System.Windows.Forms.Label
    $tipLbl.Text = "将视频或模拟器窗口拖到屏幕右侧，或按  Win + Shift + →  直接移入眼镜`n按  ESC  或点击左下方按钮可临时隐藏黑屏操作桌面（眼镜画面保持不断）"
    $tipLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5)
    $tipLbl.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
    $tipLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $tipLbl.Location = New-Object System.Drawing.Point(0, 146)
    $tipLbl.Size = New-Object System.Drawing.Size(780, 56)

    $btnHide = New-Object System.Windows.Forms.Button
    $btnHide.Text = '临时隐藏黑屏（操作桌面）'
    $btnHide.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11)
    $btnHide.Size = New-Object System.Drawing.Size(240, 48)
    $btnHide.Location = New-Object System.Drawing.Point(138, 224)
    $btnHide.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnHide.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(62, 68, 82)
    $btnHide.FlatAppearance.BorderSize = 1
    $btnHide.BackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
    $btnHide.ForeColor = [System.Drawing.Color]::FromArgb(229, 231, 235)
    $btnHide.Cursor = [System.Windows.Forms.Cursors]::Hand

    $btnStop = New-Object System.Windows.Forms.Button
    $btnStop.Text = '停止投屏并恢复电脑屏幕'
    $btnStop.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $btnStop.Size = New-Object System.Drawing.Size(240, 48)
    $btnStop.Location = New-Object System.Drawing.Point(402, 224)
    $btnStop.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnStop.FlatAppearance.BorderSize = 0
    $btnStop.BackColor = [System.Drawing.Color]::FromArgb(196, 62, 62)
    $btnStop.ForeColor = [System.Drawing.Color]::White
    $btnStop.Cursor = [System.Windows.Forms.Cursors]::Hand

    $panel.Controls.AddRange(@($statusLbl, $infoLbl, $liveStatLbl, $tipLbl, $btnHide, $btnStop))
    $blackForm.Controls.Add($panel)

    $miniBar = New-Object System.Windows.Forms.Form
    $miniBar.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $miniBar.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $miniBar.Size = New-Object System.Drawing.Size(340, 48)
    $miniBar.Location = New-Object System.Drawing.Point(
        [int]($priBounds.X + ($priBounds.Width - 340) / 2),
        [int]($priBounds.Y + 14)
    )
    $miniBar.BackColor = [System.Drawing.Color]::FromArgb(20, 24, 32)
    $miniBar.TopMost = $true
    $miniBar.ShowInTaskbar = $false

    $miniRestore = New-Object System.Windows.Forms.Button
    $miniRestore.Text = '恢复黑屏遮罩'
    $miniRestore.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $miniRestore.Size = New-Object System.Drawing.Size(156, 34)
    $miniRestore.Location = New-Object System.Drawing.Point(10, 7)
    $miniRestore.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniRestore.FlatAppearance.BorderSize = 0
    $miniRestore.BackColor = [System.Drawing.Color]::FromArgb(46, 125, 92)
    $miniRestore.ForeColor = [System.Drawing.Color]::White
    $miniRestore.Cursor = [System.Windows.Forms.Cursors]::Hand

    $miniStop = New-Object System.Windows.Forms.Button
    $miniStop.Text = '停止投屏'
    $miniStop.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $miniStop.Size = New-Object System.Drawing.Size(154, 34)
    $miniStop.Location = New-Object System.Drawing.Point(176, 7)
    $miniStop.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniStop.FlatAppearance.BorderSize = 0
    $miniStop.BackColor = [System.Drawing.Color]::FromArgb(196, 62, 62)
    $miniStop.ForeColor = [System.Drawing.Color]::White
    $miniStop.Cursor = [System.Windows.Forms.Cursors]::Hand

    $miniBar.Controls.AddRange(@($miniRestore, $miniStop))

    $script:userStopped = $false
    $stopAction = {
        $script:userStopped = $true
        $miniBar.Close()
        $blackForm.Close()
    }
    $hideAction = {
        $blackForm.Hide()
        $miniBar.Show()
    }
    $restoreAction = {
        $miniBar.Hide()
        $blackForm.Show()
        $blackForm.Activate()
    }

    $btnHide.Add_Click($hideAction)
    $btnStop.Add_Click($stopAction)
    $miniRestore.Add_Click($restoreAction)
    $miniStop.Add_Click($stopAction)
    $blackForm.Add_KeyDown({
        if ($_.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            & $hideAction
        }
    })
    $blackForm.Add_FormClosing({
        if (-not $script:userStopped) {
            $script:userStopped = $true
            $miniBar.Close()
        }
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        if ($ffStreamer -and $ffStreamer.IsRunning) {
            $liveStatLbl.Text = ("实时: {0:F1} fps  ·  {1:F2} Mbps  ·  发送耗时 {2:F2} ms  ·  队列上限 {3} 帧" -f $ffStreamer.CurrentFps, $ffStreamer.CurrentMbps, $ffStreamer.LastSendMs, $profile.MaxQueued)
        }
        $dead = $false
        $errMsg = ''
        if ($senderProc -and $senderProc.HasExited) {
            $dead = $true
            $errMsg = "发送进程已退出（code $($senderProc.ExitCode)）"
        } elseif ($ffStreamer -and -not $ffStreamer.IsRunning) {
            $dead = $true
            $errMsg = "编码器已退出（code $($ffStreamer.ExitCode)）"
        }
        if ($dead -and -not $script:userStopped) {
            $timer.Stop()
            $statusLbl.Text = '●  投屏连接已断开'
            $infoLbl.Text = "$errMsg，请检查数据线后点击停止恢复"
            $infoLbl.ForeColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
            $miniBar.Hide()
            $blackForm.Show()
            $blackForm.Activate()
        }
    })
    $timer.Start()

    [System.Windows.Forms.Application]::Run($blackForm)
    $timer.Stop()
} catch {
    Show-ErrBox $_.Exception.Message
    exit 1
} finally {
    if ($senderProc -and -not $senderProc.HasExited) {
        try { $senderProc.Kill(); [void]$senderProc.WaitForExit(2000) } catch {}
    }
    if ($ffStreamer) {
        try { $ffStreamer.Dispose() } catch {}
    }
    if ($didModifyDevice -and $serial) {
        Write-Info 'Stopping N3 receiver and restoring stock DJI UI...'
        $ui = Stop-N3ReceiverAndRestoreUi -AdbExe $adb -Serial $serial -Port $port -DidForward $didForward -RestoreUi $stockUiStopped
        if ($ui) {
            Write-Info "Stock UI status: init.svc.dji_glasses=$ui"
        }
    }
    if ($didExtend) {
        Write-Info 'Restoring laptop to single-screen mode (DisplaySwitch /internal)...'
        try { & DisplaySwitch.exe /internal } catch {}
    }
}
