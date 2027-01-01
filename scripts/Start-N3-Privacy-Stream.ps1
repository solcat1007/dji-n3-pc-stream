param(
    [ValidateSet('auto', 'dxgi-nvenc', 'd3d11-nvenc', 'qsv-zc', 'amf-d3d11', 'cpu-x264')]
    [string]$Encoder = 'auto',
    [ValidateSet('ultra', 'balanced', 'quality')]
    [string]$LatencyMode = 'ultra',
    [ValidateSet('extend-privacy', 'extend', 'clone', 'external', 'internal', 'ask')]
    [string]$ProjectionMode = 'extend-privacy',
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [int]$Width = 1920,
    [int]$Height = 1080,
    [int]$Fps = 60,
    [int]$BitrateMbps = 12,
    [int]$DurationSec = 0,
    [int]$IpcPort = 5575,
    [switch]$LaunchHub,
    [switch]$NoHud,
    [switch]$UsbAdbOnly
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'N3StreamCommon.ps1')
Initialize-N3Types

# Enable Per-Monitor DPI awareness so overlay/toast coordinates match real pixels cleanly
if (-not ('N3DpiHelper' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class N3DpiHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    public static void EnablePerMonitorV2() {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
    }
}
'@
}
[N3DpiHelper]::EnablePerMonitorV2()

$adb = Join-Path $OpenN3Dir 'bin\adb.exe'
$nativeSender = Join-Path $OpenN3Dir 'bin\n3_dxgi_nvenc.exe'
$ffmpegExe = Join-Path $OpenN3Dir 'bin\ffmpeg.exe'
$rxLocal = Join-Path $OpenN3Dir '_internal\device\prebuilt\n3_video0_rx'
$rxManifest = Join-Path $OpenN3Dir '_internal\device\prebuilt\SHA256SUMS.txt'
$hubScript = Join-Path $PSScriptRoot 'N3-HeadTrack-Hub.ps1'
$remoteDir = '/data/local/tmp/odji'
$remoteRx = "$remoteDir/n3_video0_rx"
$remoteLog = "$remoteDir/video0_rx.log"
$port = 5572
$rndisHost = '192.168.60.2'
$headless = ($DurationSec -gt 0)

function Write-Info([string]$msg) { Write-Host "[N3-Projection] $msg" -ForegroundColor Cyan }

function Show-ErrBox([string]$msg) {
    Write-Host "[N3-Projection] ERROR: $msg" -ForegroundColor Red
    if (-not $headless) {
        [void][System.Windows.Forms.MessageBox]::Show(
            $msg,
            'N3 投屏启动失败',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
    }
}

function Get-ModeDisplayName([string]$m) {
    switch ($m) {
        'extend-privacy' { return '扩展 + 防窥黑屏' }
        'extend'         { return '扩展（保留电脑屏）' }
        'clone'          { return '复制同屏' }
        'external'       { return '仅第二屏（电脑熄屏）' }
        'internal'       { return '仅电脑屏直投' }
        default          { return $m }
    }
}

function Show-ProjectionPicker([string]$DefaultLatency, [bool]$DefaultLaunchHub) {
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'DJI Goggles N3  ·  投屏与投影模式选择'
    $dlg.Size = New-Object System.Drawing.Size(520, 440)
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.BackColor = [System.Drawing.Color]::FromArgb(14, 17, 23)
    $dlg.ForeColor = [System.Drawing.Color]::FromArgb(236, 240, 245)
    $dlg.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = '选择 N3 眼镜投影模式（Win + P 全适配）'
    $title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 13, [System.Drawing.FontStyle]::Bold)
    $title.Location = New-Object System.Drawing.Point(22, 18)
    $title.Size = New-Object System.Drawing.Size(470, 28)

    $sub = New-Object System.Windows.Forms.Label
    $sub.Text = '投屏中随时按 Ctrl+Alt+1/2/3/4/0 热切换，Ctrl+Alt+Backspace 紧急停止恢复'
    $sub.ForeColor = [System.Drawing.Color]::FromArgb(148, 160, 178)
    $sub.Location = New-Object System.Drawing.Point(22, 48)
    $sub.Size = New-Object System.Drawing.Size(470, 22)

    $rExtPri = New-Object System.Windows.Forms.RadioButton
    $rExtPri.Text = '扩展 + 防窥黑屏（推荐：虚拟 1080p，主屏暗色遮罩可 ESC 临时显示）'
    $rExtPri.Location = New-Object System.Drawing.Point(28, 82)
    $rExtPri.Size = New-Object System.Drawing.Size(460, 30)
    $rExtPri.Checked = $true

    $rExt = New-Object System.Windows.Forms.RadioButton
    $rExt.Text = '扩展普通（虚拟 1080p 副屏，笔记本屏幕正常显示）'
    $rExt.Location = New-Object System.Drawing.Point(28, 116)
    $rExt.Size = New-Object System.Drawing.Size(460, 30)

    $rClone = New-Object System.Windows.Forms.RadioButton
    $rClone.Text = '复制同屏（电脑与眼镜显示完全一样的画面）'
    $rClone.Location = New-Object System.Drawing.Point(28, 150)
    $rClone.Size = New-Object System.Drawing.Size(460, 30)

    $rExternal = New-Object System.Windows.Forms.RadioButton
    $rExternal.Text = '仅第二屏（电脑实体屏彻底熄灭，含断线/崩溃自动恢复）'
    $rExternal.ForeColor = [System.Drawing.Color]::FromArgb(248, 196, 113)
    $rExternal.Location = New-Object System.Drawing.Point(28, 184)
    $rExternal.Size = New-Object System.Drawing.Size(460, 30)

    $rInternal = New-Object System.Windows.Forms.RadioButton
    $rInternal.Text = '仅电脑屏直投（不切换多屏，直接抓取笔记本主屏）'
    $rInternal.Location = New-Object System.Drawing.Point(28, 218)
    $rInternal.Size = New-Object System.Drawing.Size(460, 30)

    $lblLat = New-Object System.Windows.Forms.Label
    $lblLat.Text = '延迟档位：'
    $lblLat.Location = New-Object System.Drawing.Point(28, 266)
    $lblLat.Size = New-Object System.Drawing.Size(84, 24)

    $cmbLat = New-Object System.Windows.Forms.ComboBox
    $cmbLat.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $cmbLat.Location = New-Object System.Drawing.Point(112, 262)
    $cmbLat.Size = New-Object System.Drawing.Size(180, 26)
    [void]$cmbLat.Items.Add('ultra（极速低延迟）')
    [void]$cmbLat.Items.Add('balanced（均衡）')
    [void]$cmbLat.Items.Add('quality（画质优先）')
    $cmbLat.SelectedIndex = switch ($DefaultLatency) { 'ultra' { 0 } 'balanced' { 1 } default { 2 } }

    $chkHub = New-Object System.Windows.Forms.CheckBox
    $chkHub.Text = '同时启动「陀螺仪 & RC Motion 3 手柄控制中心」'
    $chkHub.Location = New-Object System.Drawing.Point(28, 302)
    $chkHub.Size = New-Object System.Drawing.Size(440, 26)
    $chkHub.Checked = $DefaultLaunchHub

    $btnGo = New-Object System.Windows.Forms.Button
    $btnGo.Text = '开始投屏'
    $btnGo.Size = New-Object System.Drawing.Size(180, 42)
    $btnGo.Location = New-Object System.Drawing.Point(110, 344)
    $btnGo.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnGo.FlatAppearance.BorderSize = 0
    $btnGo.BackColor = [System.Drawing.Color]::FromArgb(46, 134, 96)
    $btnGo.ForeColor = [System.Drawing.Color]::White
    $btnGo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.Size = New-Object System.Drawing.Size(120, 42)
    $btnCancel.Location = New-Object System.Drawing.Point(308, 344)
    $btnCancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnCancel.BackColor = [System.Drawing.Color]::FromArgb(38, 44, 54)
    $btnCancel.ForeColor = [System.Drawing.Color]::White

    $script:picked = $null
    $btnGo.Add_Click({
        $m = if ($rExtPri.Checked) { 'extend-privacy' }
             elseif ($rExt.Checked) { 'extend' }
             elseif ($rClone.Checked) { 'clone' }
             elseif ($rExternal.Checked) { 'external' }
             else { 'internal' }
        $lat = switch ($cmbLat.SelectedIndex) { 0 { 'ultra' } 1 { 'balanced' } default { 'quality' } }
        $script:picked = [PSCustomObject]@{ Mode = $m; Latency = $lat; LaunchHub = $chkHub.Checked }
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dlg.Close()
    })
    $btnCancel.Add_Click({
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $dlg.Close()
    })

    $dlg.Controls.AddRange(@($title, $sub, $rExtPri, $rExt, $rClone, $rExternal, $rInternal, $lblLat, $cmbLat, $chkHub, $btnGo, $btnCancel))
    $dr = $dlg.ShowDialog()
    $dlg.Dispose()
    if ($dr -eq [System.Windows.Forms.DialogResult]::OK) { return $script:picked }
    return $null
}

if ($ProjectionMode -eq 'ask') {
    if ($headless) {
        $ProjectionMode = 'extend-privacy'
    } else {
        $choice = Show-ProjectionPicker -DefaultLatency $LatencyMode -DefaultLaunchHub ([bool]$LaunchHub)
        if (-not $choice) { exit 0 }
        $ProjectionMode = $choice.Mode
        $LatencyMode = $choice.Latency
        $LaunchHub = [bool]$choice.LaunchHub
    }
}

$profile = Get-N3LatencyProfile -LatencyMode $LatencyMode
$effectiveNoHud = $NoHud -or $profile.ForceNoHud

$didSwitchProjection = $false
$extWatchdog = $null
$didModifyDevice = $false
$didForward = $false
$stockUiStopped = $false
$senderProc = $null
$ffStreamer = $null
$ipcUdp = $null
$serial = ''
$script:currentMode = $ProjectionMode
$script:privacyOn = ($ProjectionMode -eq 'extend-privacy')
$script:currentOut = $null
$script:selectedEncoder = ''
$script:transport = $null

function Stop-CurrentSender {
    if ($script:senderProc) {
        try {
            if (-not $script:senderProc.HasExited) {
                $script:senderProc.Kill()
                [void]$script:senderProc.WaitForExit(1500)
            }
        } catch {}
        $script:senderProc = $null
    }
    if ($script:ffStreamer) {
        try { $script:ffStreamer.Dispose() } catch {}
        $script:ffStreamer = $null
    }
}

function Start-CurrentSender([int]$OutputIndex, [uint32]$VendorId) {
    if ($script:selectedEncoder -eq 'dxgi-nvenc') {
        $bitrateBps = $BitrateMbps * 1000000
        $senderArgs = @(
            '--host', $script:transport.Host,
            '--port', "$port",
            '--fps', "$Fps",
            '--max-fps', "$Fps",
            '--width', "$Width",
            '--height', "$Height",
            '--bitrate', "$bitrateBps",
            '--gop', '120',
            '--idr-refresh-sec', "$($profile.IdrRefreshSec)",
            '--reconnect-sec', '10',
            '--output', "$OutputIndex"
        )
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $nativeSender
        $psi.Arguments = ($senderArgs -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $script:senderProc = [System.Diagnostics.Process]::Start($psi)
    } else {
        $ffArgs = Build-N3FfmpegArgs -Mode $script:selectedEncoder -OutputIdx $OutputIndex -AdapterVendorId $VendorId -Width $Width -Height $Height -Fps $Fps -BitrateMbps $BitrateMbps -Gop 120 -VbvDivisor $profile.VbvDivisor
        $script:ffStreamer = New-Object N3FfmpegStreamer($ffmpegExe, $ffArgs, $script:transport.Host, $port)
        $script:ffStreamer.StartBackground()
    }
}

function Get-WinModeFromUiMode([string]$uiMode) {
    if ($uiMode -eq 'extend-privacy') { return 'extend' }
    return $uiMode
}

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
        $script:selectedEncoder = $probe.Selected
    } else {
        $probe = Test-N3Encoders -NativeExe $nativeSender -FfmpegExe $ffmpegExe -Only $Encoder
        if (-not $probe.Selected) {
            throw "指定的编码器 '$Encoder' 当前不可用：$($probe.Details[$Encoder])"
        }
        $script:selectedEncoder = $Encoder
    }
    Write-Info "Selected encoder: $($script:selectedEncoder) (mode=$ProjectionMode, latency=$LatencyMode, max-queued=$($profile.MaxQueued), nframes=$($profile.NFrames))"

    # 2. Switch Windows projection mode
    $winMode = Get-WinModeFromUiMode $ProjectionMode
    if ($winMode -ne 'internal') {
        $didSwitchProjection = $true
        if ($winMode -eq 'external') {
            $extWatchdog = Start-N3ExternalWatchdog -ParentPid $PID
            Write-Info 'External mode safety watchdog active'
        }
    }
    Write-Info "Applying Windows projection mode /$winMode..."
    $proj = Set-N3ProjectionMode -Mode $winMode -Width $Width -Height $Height -Fps $Fps
    $script:currentOut = $proj.Output
    Write-Info "Selected output=$($script:currentOut.OutputIndex) ($($script:currentOut.DeviceName), $($script:currentOut.AdapterName), $($script:currentOut.Width)x$($script:currentOut.Height)@$($script:currentOut.RefreshHz)Hz)"

    # 3. Connect to N3
    $dev = Find-N3Device -AdbExe $adb
    $serial = $dev.Serial
    Write-Info "Connected: $serial (e3t_zv300, fw $($dev.Firmware), root ADB)"

    # 4. Sync receiver (zero /system or /vendor writes)
    $didModifyDevice = $true
    $sha12 = Sync-N3Receiver -AdbExe $adb -Serial $serial -RxLocal $rxLocal -RxManifest $rxManifest -RemoteDir $remoteDir -RemoteRx $remoteRx
    Write-Info "Receiver binary SHA-256 OK ($sha12)"

    # 5. Stop stock UI & start low-latency receiver with 12s reconnect grace for mode hot-switches
    Write-Info 'Stopping stock DJI UI...'
    $stockUiStopped = $true
    Stop-N3StockUi -AdbExe $adb -Serial $serial
    Start-N3Receiver -AdbExe $adb -Serial $serial -RemoteRx $remoteRx -RemoteLog $remoteLog -Port $port -Width $Width -Height $Height -NFrames $profile.NFrames -MaxQueued $profile.MaxQueued -ReconnectGraceMs 12000 -NoHud:$effectiveNoHud

    # 6. Transport selection
    $script:transport = Resolve-N3Transport -AdbExe $adb -Serial $serial -RndisHost $rndisHost -Port $port -UsbAdbOnly:$UsbAdbOnly
    $didForward = $script:transport.DidForward
    Write-Info "Transport: $($script:transport.Label) ($($script:transport.Host):$port)"

    # 7. Headless smoke test path
    if ($headless) {
        if ($script:selectedEncoder -eq 'dxgi-nvenc') {
            $bitrateBps = $BitrateMbps * 1000000
            $senderArgs = @(
                '--host', $script:transport.Host,
                '--port', "$port",
                '--fps', "$Fps",
                '--max-fps', "$Fps",
                '--width', "$Width",
                '--height', "$Height",
                '--bitrate', "$bitrateBps",
                '--gop', '120',
                '--idr-refresh-sec', "$($profile.IdrRefreshSec)",
                '--reconnect-sec', '10',
                '--output', "$($script:currentOut.OutputIndex)",
                '--duration', "$DurationSec"
            )
            Write-Info "Smoke test: dxgi-nvenc for ${DurationSec}s on mode=$ProjectionMode output=$($script:currentOut.OutputIndex)..."
            & $nativeSender @senderArgs
            $ec = $LASTEXITCODE
            Write-Info "Sender exited with code $ec"
            if ($ec -ne 0) { throw "n3_dxgi_nvenc exited with code $ec" }
        } else {
            $ffArgs = Build-N3FfmpegArgs -Mode $script:selectedEncoder -OutputIdx $script:currentOut.OutputIndex -AdapterVendorId $script:currentOut.VendorId -Width $Width -Height $Height -Fps $Fps -BitrateMbps $BitrateMbps -Gop 120 -VbvDivisor $profile.VbvDivisor
            Write-Info "Smoke test: $($script:selectedEncoder) for ${DurationSec}s on mode=$ProjectionMode output=$($script:currentOut.OutputIndex)..."
            $script:ffStreamer = New-Object N3FfmpegStreamer($ffmpegExe, $ffArgs, $script:transport.Host, $port)
            $ec = $script:ffStreamer.Run($DurationSec, $true)
            if ($ec -ne 0) { throw "$($script:selectedEncoder) streamer failed (code $ec): $($script:ffStreamer.LastError)" }
        }
        return
    }

    # Optional companion hub launch
    if ($LaunchHub -and (Test-Path -LiteralPath $hubScript)) {
        Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$hubScript | Out-Null
    }

    # 8. Start background sender
    Start-CurrentSender -OutputIndex $script:currentOut.OutputIndex -VendorId $script:currentOut.VendorId

    # 9. Bind local UDP IPC socket (127.0.0.1:5575) for controller / Hub hot-switch commands
    try {
        $ipcUdp = New-Object System.Net.Sockets.UdpClient
        $ipcUdp.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
        $ipcUdp.Client.Bind((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, $IpcPort)))
        $ipcUdp.Client.Blocking = $false
        Write-Info "IPC listening on UDP 127.0.0.1:$IpcPort"
    } catch {
        Write-Info "WARN: UDP IPC bind failed on ${IpcPort}: $($_.Exception.Message)"
        $ipcUdp = $null
    }

    # 10. UI Forms (Privacy Overlay + Floating MiniBar + N3 Corner OSD Toast)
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
    $panel.Size = New-Object System.Drawing.Size(860, 380)
    $panel.Location = New-Object System.Drawing.Point(
        [int](($priBounds.Width - 860) / 2),
        [int](($priBounds.Height - 380) / 2)
    )
    $panel.BackColor = [System.Drawing.Color]::Transparent

    $statusLbl = New-Object System.Windows.Forms.Label
    $statusLbl.Text = '●  正在投屏至 DJI Goggles N3'
    $statusLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 24, [System.Drawing.FontStyle]::Bold)
    $statusLbl.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
    $statusLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $statusLbl.Location = New-Object System.Drawing.Point(0, 8)
    $statusLbl.Size = New-Object System.Drawing.Size(860, 56)

    $infoLbl = New-Object System.Windows.Forms.Label
    $infoLbl.Text = "$(Get-ModeDisplayName $script:currentMode)  ·  ${Width}×${Height}@${Fps}fps  ·  $BitrateMbps Mbps  ·  $($script:selectedEncoder)  ·  $LatencyMode  ·  $($script:transport.Label)"
    $infoLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11.5)
    $infoLbl.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
    $infoLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $infoLbl.Location = New-Object System.Drawing.Point(0, 72)
    $infoLbl.Size = New-Object System.Drawing.Size(860, 32)

    $liveStatLbl = New-Object System.Windows.Forms.Label
    $liveStatLbl.Text = "队列上限: $($profile.MaxQueued) 帧  ·  解码池: $($profile.NFrames) 帧  ·  热切换 IPC: 127.0.0.1:$IpcPort"
    $liveStatLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $liveStatLbl.ForeColor = [System.Drawing.Color]::FromArgb(120, 160, 220)
    $liveStatLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $liveStatLbl.Location = New-Object System.Drawing.Point(0, 106)
    $liveStatLbl.Size = New-Object System.Drawing.Size(860, 24)

    $tipLbl = New-Object System.Windows.Forms.Label
    $tipLbl.Text = "热切换: Ctrl+Alt+1 扩展防窥  |  2 扩展  |  3 复制  |  4 仅第二屏  |  0 仅电脑屏  |  B 黑屏开关`n按  ESC  隐藏黑屏操作桌面  ·  紧急停止恢复电脑屏幕: Ctrl+Alt+Backspace"
    $tipLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.2)
    $tipLbl.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
    $tipLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $tipLbl.Location = New-Object System.Drawing.Point(0, 140)
    $tipLbl.Size = New-Object System.Drawing.Size(860, 52)

    # Mode buttons row
    $btnMExtPri = New-Object System.Windows.Forms.Button
    $btnMExtPri.Text = '扩展防窥 (1)'
    $btnMExt = New-Object System.Windows.Forms.Button
    $btnMExt.Text = '扩展普通 (2)'
    $btnMClone = New-Object System.Windows.Forms.Button
    $btnMClone.Text = '复制同屏 (3)'
    $btnMExternal = New-Object System.Windows.Forms.Button
    $btnMExternal.Text = '仅第二屏 (4)'
    $btnMInternal = New-Object System.Windows.Forms.Button
    $btnMInternal.Text = '仅电脑屏 (0)'

    $modeBtns = @($btnMExtPri, $btnMExt, $btnMClone, $btnMExternal, $btnMInternal)
    for ($i = 0; $i -lt $modeBtns.Count; $i++) {
        $b = $modeBtns[$i]
        $b.Size = New-Object System.Drawing.Size(148, 38)
        $bx = [int](36 + $i * 160)
        $b.Location = New-Object System.Drawing.Point($bx, 208)
        $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(62, 72, 88)
        $b.BackColor = [System.Drawing.Color]::FromArgb(26, 32, 42)
        $b.ForeColor = [System.Drawing.Color]::FromArgb(228, 232, 238)
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    }

    $btnHide = New-Object System.Windows.Forms.Button
    $btnHide.Text = '临时隐藏黑屏（操作桌面）'
    $btnHide.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11)
    $btnHide.Size = New-Object System.Drawing.Size(250, 48)
    $btnHide.Location = New-Object System.Drawing.Point(168, 276)
    $btnHide.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnHide.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(62, 68, 82)
    $btnHide.BackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
    $btnHide.ForeColor = [System.Drawing.Color]::FromArgb(229, 231, 235)
    $btnHide.Cursor = [System.Windows.Forms.Cursors]::Hand

    $btnStop = New-Object System.Windows.Forms.Button
    $btnStop.Text = '停止投屏并恢复电脑屏幕'
    $btnStop.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $btnStop.Size = New-Object System.Drawing.Size(250, 48)
    $btnStop.Location = New-Object System.Drawing.Point(442, 276)
    $btnStop.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnStop.FlatAppearance.BorderSize = 0
    $btnStop.BackColor = [System.Drawing.Color]::FromArgb(196, 62, 62)
    $btnStop.ForeColor = [System.Drawing.Color]::White
    $btnStop.Cursor = [System.Windows.Forms.Cursors]::Hand

    $panel.Controls.AddRange(@($statusLbl, $infoLbl, $liveStatLbl, $tipLbl, $btnMExtPri, $btnMExt, $btnMClone, $btnMExternal, $btnMInternal, $btnHide, $btnStop))
    $blackForm.Controls.Add($panel)

    # Compact floating mini bar (shown whenever overlay is hidden or in extend/clone/internal)
    $miniBar = New-Object System.Windows.Forms.Form
    $miniBar.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $miniBar.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $miniBar.Size = New-Object System.Drawing.Size(650, 48)
    $miniBar.Location = New-Object System.Drawing.Point(
        [int]($priBounds.X + ($priBounds.Width - 650) / 2),
        [int]($priBounds.Y + 14)
    )
    $miniBar.BackColor = [System.Drawing.Color]::FromArgb(20, 24, 32)
    $miniBar.TopMost = $true
    $miniBar.ShowInTaskbar = $false

    $miniRestore = New-Object System.Windows.Forms.Button
    $miniRestore.Text = '黑屏遮罩'
    $miniRestore.Size = New-Object System.Drawing.Size(92, 34)
    $miniRestore.Location = New-Object System.Drawing.Point(8, 7)
    $miniRestore.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniRestore.FlatAppearance.BorderSize = 0
    $miniRestore.BackColor = [System.Drawing.Color]::FromArgb(46, 125, 92)
    $miniRestore.ForeColor = [System.Drawing.Color]::White

    $miniExt = New-Object System.Windows.Forms.Button
    $miniExt.Text = '扩展'
    $miniExt.Size = New-Object System.Drawing.Size(68, 34)
    $miniExt.Location = New-Object System.Drawing.Point(108, 7)
    $miniExt.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniExt.BackColor = [System.Drawing.Color]::FromArgb(38, 46, 60)
    $miniExt.ForeColor = [System.Drawing.Color]::White

    $miniClone = New-Object System.Windows.Forms.Button
    $miniClone.Text = '复制'
    $miniClone.Size = New-Object System.Drawing.Size(68, 34)
    $miniClone.Location = New-Object System.Drawing.Point(184, 7)
    $miniClone.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniClone.BackColor = [System.Drawing.Color]::FromArgb(38, 46, 60)
    $miniClone.ForeColor = [System.Drawing.Color]::White

    $miniExternal = New-Object System.Windows.Forms.Button
    $miniExternal.Text = '仅第二屏'
    $miniExternal.Size = New-Object System.Drawing.Size(88, 34)
    $miniExternal.Location = New-Object System.Drawing.Point(260, 7)
    $miniExternal.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniExternal.BackColor = [System.Drawing.Color]::FromArgb(120, 82, 34)
    $miniExternal.ForeColor = [System.Drawing.Color]::White

    $miniInternal = New-Object System.Windows.Forms.Button
    $miniInternal.Text = '仅电脑屏'
    $miniInternal.Size = New-Object System.Drawing.Size(88, 34)
    $miniInternal.Location = New-Object System.Drawing.Point(356, 7)
    $miniInternal.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniInternal.BackColor = [System.Drawing.Color]::FromArgb(38, 46, 60)
    $miniInternal.ForeColor = [System.Drawing.Color]::White

    $miniModeLbl = New-Object System.Windows.Forms.Label
    $miniModeLbl.Text = (Get-ModeDisplayName $script:currentMode)
    $miniModeLbl.ForeColor = [System.Drawing.Color]::FromArgb(148, 195, 175)
    $miniModeLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $miniModeLbl.Location = New-Object System.Drawing.Point(450, 7)
    $miniModeLbl.Size = New-Object System.Drawing.Size(102, 34)

    $miniStop = New-Object System.Windows.Forms.Button
    $miniStop.Text = '停止'
    $miniStop.Size = New-Object System.Drawing.Size(84, 34)
    $miniStop.Location = New-Object System.Drawing.Point(558, 7)
    $miniStop.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $miniStop.FlatAppearance.BorderSize = 0
    $miniStop.BackColor = [System.Drawing.Color]::FromArgb(196, 62, 62)
    $miniStop.ForeColor = [System.Drawing.Color]::White

    $miniBar.Controls.AddRange(@($miniRestore, $miniExt, $miniClone, $miniExternal, $miniInternal, $miniModeLbl, $miniStop))

    # Translucent corner OSD toast (auto-hides after 1.6s)
    $toast = New-Object System.Windows.Forms.Form
    $toast.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $toast.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $toast.Size = New-Object System.Drawing.Size(380, 56)
    $toast.BackColor = [System.Drawing.Color]::FromArgb(16, 22, 30)
    $toast.Opacity = 0.88
    $toast.TopMost = $true
    $toast.ShowInTaskbar = $false

    $toastLbl = New-Object System.Windows.Forms.Label
    $toastLbl.Dock = [System.Windows.Forms.DockStyle]::Fill
    $toastLbl.ForeColor = [System.Drawing.Color]::FromArgb(240, 245, 250)
    $toastLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
    $toastLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $toast.Controls.Add($toastLbl)
    $script:toastTicks = 0

    function Show-N3Toast([string]$text) {
        $sec = [System.Windows.Forms.Screen]::AllScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
        $tb = if ($sec -and $script:currentMode -in @('extend-privacy', 'extend')) { $sec.Bounds } else { [System.Windows.Forms.Screen]::PrimaryScreen.Bounds }
        $toast.Location = New-Object System.Drawing.Point([int]($tb.X + ($tb.Width - $toast.Width) / 2), [int]($tb.Y + 34))
        $toastLbl.Text = $text
        $toast.Show()
        $script:toastTicks = 8 # ~1.6s at 200ms timer
    }

    function Update-UiForMode {
        $infoLbl.Text = "$(Get-ModeDisplayName $script:currentMode)  ·  ${Width}×${Height}@${Fps}fps  ·  $BitrateMbps Mbps  ·  $($script:selectedEncoder)  ·  $LatencyMode  ·  $($script:transport.Label)"
        $miniModeLbl.Text = switch ($script:currentMode) {
            'extend-privacy' { '扩展防窥' }
            'extend'         { '扩展普通' }
            'clone'          { '复制同屏' }
            'external'       { '仅第二屏' }
            'internal'       { '仅电脑屏' }
            default          { $script:currentMode }
        }
        $pb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $blackForm.Bounds = $pb
        $panel.Location = New-Object System.Drawing.Point([int](($pb.Width - 860) / 2), [int](($pb.Height - 380) / 2))
        $miniBar.Location = New-Object System.Drawing.Point([int]($pb.X + ($pb.Width - 650) / 2), [int]($pb.Y + 14))
        if ($script:currentMode -eq 'extend-privacy' -and $script:privacyOn) {
            $miniBar.Hide()
            $blackForm.Show()
            $blackForm.Activate()
        } else {
            $blackForm.Hide()
            if ($script:currentMode -ne 'external') {
                $miniBar.Show()
            } else {
                $miniBar.Hide()
            }
        }
    }

    $script:switching = $false
    $switchModeAction = {
        param([string]$newMode)
        if ($script:switching -or -not $newMode) { return }
        if ($newMode -eq 'extend-privacy' -and $script:currentMode -eq 'extend-privacy' -and $script:privacyOn) { return }
        $script:switching = $true
        try {
            $winNew = Get-WinModeFromUiMode $newMode
            $winOld = Get-WinModeFromUiMode $script:currentMode
            Show-N3Toast "正在切换：$(Get-ModeDisplayName $newMode)..."
            Stop-CurrentSender

            if ($winNew -ne $winOld) {
                if ($winNew -eq 'external' -and -not $extWatchdog) {
                    $extWatchdog = Start-N3ExternalWatchdog -ParentPid $PID
                }
                if ($winNew -ne 'internal') { $didSwitchProjection = $true }
                $proj2 = Set-N3ProjectionMode -Mode $winNew -Width $Width -Height $Height -Fps $Fps
                $script:currentOut = $proj2.Output
                if ($winNew -ne 'external' -and $extWatchdog) {
                    Stop-N3ExternalWatchdog -Watchdog $extWatchdog
                    $extWatchdog = $null
                }
            }

            $script:currentMode = $newMode
            $script:privacyOn = ($newMode -eq 'extend-privacy')

            # Ensure receiver is alive (it holds VIDEO0 for 12s grace, restart only if exited)
            [void](Restart-N3ReceiverIfNeeded -AdbExe $adb -Serial $serial -RemoteRx $remoteRx -RemoteLog $remoteLog -Port $port -Width $Width -Height $Height -NFrames $profile.NFrames -MaxQueued $profile.MaxQueued -ReconnectGraceMs 12000 -NoHud:$effectiveNoHud)

            Start-CurrentSender -OutputIndex $script:currentOut.OutputIndex -VendorId $script:currentOut.VendorId
            Update-UiForMode
            Show-N3Toast "已切换：$(Get-ModeDisplayName $newMode)"
        } catch {
            # Safety fallback to internal on switch error from external
            if ($script:currentMode -eq 'external') {
                try { & DisplaySwitch.exe /internal } catch {}
                if ($extWatchdog) { Stop-N3ExternalWatchdog -Watchdog $extWatchdog; $extWatchdog = $null }
                $script:currentMode = 'internal'
                $script:privacyOn = $false
                Update-UiForMode
            }
            Show-N3Toast "切换失败：$($_.Exception.Message)"
        } finally {
            $script:switching = $false
        }
    }

    # Dummy hidden anchor form so Application.Run stays alive cleanly across mode switches (even in /external where both forms hide!)
    $keeper = New-Object System.Windows.Forms.Form
    $keeper.Opacity = 0
    $keeper.ShowInTaskbar = $false
    $keeper.Size = New-Object System.Drawing.Size(1, 1)
    $keeper.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $keeper.Location = New-Object System.Drawing.Point(-32000, -32000)

    $script:userStopped = $false
    $stopAction = {
        $script:userStopped = $true
        $toast.Close()
        $miniBar.Close()
        $blackForm.Close()
        $keeper.Close()
    }
    $hideAction = {
        $script:privacyOn = $false
        $blackForm.Hide()
        $miniBar.Show()
    }
    $restoreAction = {
        if ($script:currentMode -in @('extend-privacy', 'extend')) {
            $script:currentMode = 'extend-privacy'
            $script:privacyOn = $true
            $miniBar.Hide()
            $blackForm.Show()
            $blackForm.Activate()
        } else {
            & $switchModeAction 'extend-privacy'
        }
    }
    $togglePrivacyAction = {
        if ($script:currentMode -eq 'extend-privacy' -and $script:privacyOn) {
            & $hideAction
            Show-N3Toast '已隐藏主屏防窥遮罩'
        } elseif ($script:currentMode -in @('extend-privacy', 'extend')) {
            & $restoreAction
            Show-N3Toast '已开启主屏防窥遮罩'
        } else {
            & $switchModeAction 'extend-privacy'
        }
    }

    $btnHide.Add_Click($hideAction)
    $btnStop.Add_Click($stopAction)
    $miniRestore.Add_Click($restoreAction)
    $miniStop.Add_Click($stopAction)
    $btnMExtPri.Add_Click({ & $switchModeAction 'extend-privacy' })
    $btnMExt.Add_Click({ & $switchModeAction 'extend' })
    $btnMClone.Add_Click({ & $switchModeAction 'clone' })
    $btnMExternal.Add_Click({ & $switchModeAction 'external' })
    $btnMInternal.Add_Click({ & $switchModeAction 'internal' })
    $miniExt.Add_Click({ & $switchModeAction 'extend' })
    $miniClone.Add_Click({ & $switchModeAction 'clone' })
    $miniExternal.Add_Click({ & $switchModeAction 'external' })
    $miniInternal.Add_Click({ & $switchModeAction 'internal' })

    $blackForm.Add_KeyDown({
        if ($_.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            & $hideAction
        }
    })
    $blackForm.Add_FormClosing({
        if (-not $script:userStopped) {
            $script:userStopped = $true
            $toast.Close()
            $miniBar.Close()
            $keeper.Close()
        }
    })
    $miniBar.Add_FormClosing({
        if (-not $script:userStopped -and $script:currentMode -ne 'external') {
            $script:userStopped = $true
            $toast.Close()
            $blackForm.Close()
            $keeper.Close()
        }
    })

    # Initial visibility
    $script:statTicks = 0
    $script:hotkeyPrev = @{}
    function Test-HotEdge([string]$name, [bool]$pressed) {
        $prev = [bool]$script:hotkeyPrev[$name]
        $script:hotkeyPrev[$name] = $pressed
        return ($pressed -and -not $prev)
    }

    Update-UiForMode
    Show-N3Toast "已启动：$(Get-ModeDisplayName $script:currentMode)"

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 200
    $timer.Add_Tick({
        # 1. Toast countdown
        if ($script:toastTicks -gt 0) {
            $script:toastTicks--
            if ($script:toastTicks -eq 0) { $toast.Hide() }
        }

        # 2. Global hotkeys (Ctrl+Alt+1/2/3/4/0/B/Backspace)
        $ctrl = ([N3DpiHelper]::GetAsyncKeyState(0x11) -band 0x8000) -ne 0
        $alt = ([N3DpiHelper]::GetAsyncKeyState(0x12) -band 0x8000) -ne 0
        if ($ctrl -and $alt) {
            if (Test-HotEdge '1' (([N3DpiHelper]::GetAsyncKeyState(0x31) -band 0x8000) -ne 0)) { & $switchModeAction 'extend-privacy' }
            if (Test-HotEdge '2' (([N3DpiHelper]::GetAsyncKeyState(0x32) -band 0x8000) -ne 0)) { & $switchModeAction 'extend' }
            if (Test-HotEdge '3' (([N3DpiHelper]::GetAsyncKeyState(0x33) -band 0x8000) -ne 0)) { & $switchModeAction 'clone' }
            if (Test-HotEdge '4' (([N3DpiHelper]::GetAsyncKeyState(0x34) -band 0x8000) -ne 0)) { & $switchModeAction 'external' }
            if (Test-HotEdge '0' (([N3DpiHelper]::GetAsyncKeyState(0x30) -band 0x8000) -ne 0)) { & $switchModeAction 'internal' }
            if (Test-HotEdge 'B' (([N3DpiHelper]::GetAsyncKeyState(0x42) -band 0x8000) -ne 0)) { & $togglePrivacyAction }
            if (Test-HotEdge 'BS' (([N3DpiHelper]::GetAsyncKeyState(0x08) -band 0x8000) -ne 0)) { & $stopAction; return }
        } else {
            $script:hotkeyPrev = @{}
        }

        # 3. Poll local UDP IPC commands from Hub / RC Motion 3
        if ($ipcUdp) {
            while ($ipcUdp.Available -gt 0) {
                try {
                    $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
                    $bytes = $ipcUdp.Receive([ref]$ep)
                    $cmd = ([Text.Encoding]::UTF8.GetString($bytes)).Trim()
                    if ($cmd -match '^MODE:(extend-privacy|extend|clone|external|internal)$') {
                        & $switchModeAction $Matches[1]
                    } elseif ($cmd -eq 'PRIVACY:toggle') {
                        & $togglePrivacyAction
                    } elseif ($cmd -eq 'STOP') {
                        & $stopAction
                        return
                    } elseif ($cmd -match '^TOAST:(.+)$') {
                        Show-N3Toast $Matches[1]
                    }
                } catch { break }
            }
        }

        # 4. Stats & disconnect watchdog (~1 Hz)
        $script:statTicks++
        if ($script:statTicks -ge 5 -and -not $script:switching) {
            $script:statTicks = 0
            if ($script:ffStreamer -and $script:ffStreamer.IsRunning) {
                $liveStatLbl.Text = ("实时: {0:F1} fps  ·  {1:F2} Mbps  ·  发送耗时 {2:F2} ms  ·  队列上限 {3} 帧" -f $script:ffStreamer.CurrentFps, $script:ffStreamer.CurrentMbps, $script:ffStreamer.LastSendMs, $profile.MaxQueued)
            }
            $dead = $false
            $errMsg = ''
            if ($script:senderProc -and $script:senderProc.HasExited) {
                $dead = $true
                $errMsg = "发送进程已退出（code $($script:senderProc.ExitCode)）"
            } elseif ($script:ffStreamer -and -not $script:ffStreamer.IsRunning) {
                $dead = $true
                $errMsg = "编码器已退出（code $($script:ffStreamer.ExitCode)）"
            }
            if ($dead -and -not $script:userStopped) {
                # CRITICAL SAFETY: always restore laptop panel immediately if /external drops!
                if ($script:currentMode -eq 'external') {
                    try { & DisplaySwitch.exe /internal } catch {}
                    if ($extWatchdog) { Stop-N3ExternalWatchdog -Watchdog $extWatchdog; $extWatchdog = $null }
                    $script:currentMode = 'internal'
                }
                $timer.Stop()
                $statusLbl.Text = '●  投屏连接已断开（已自动恢复电脑屏幕）'
                $infoLbl.Text = "$errMsg，请检查数据线后点击停止恢复"
                $infoLbl.ForeColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
                $miniBar.Hide()
                $blackForm.Show()
                $blackForm.Activate()
            }
        }
    })
    $timer.Start()

    [System.Windows.Forms.Application]::Run($keeper)
    $timer.Stop()
} catch {
    Show-ErrBox $_.Exception.Message
    exit 1
} finally {
    Stop-CurrentSender
    if ($ipcUdp) {
        try { $ipcUdp.Close() } catch {}
    }
    if ($didModifyDevice -and $serial) {
        Write-Info 'Stopping N3 receiver and restoring stock DJI UI...'
        $ui = Stop-N3ReceiverAndRestoreUi -AdbExe $adb -Serial $serial -Port $port -DidForward $didForward -RestoreUi $stockUiStopped
        if ($ui) {
            Write-Info "Stock UI status: init.svc.dji_glasses=$ui"
        }
    }
    if ($extWatchdog) {
        Stop-N3ExternalWatchdog -Watchdog $extWatchdog
    }
    if ($didSwitchProjection) {
        Write-Info 'Restoring laptop to single-screen mode (DisplaySwitch /internal)...'
        try { & DisplaySwitch.exe /internal } catch {}
    }
}
