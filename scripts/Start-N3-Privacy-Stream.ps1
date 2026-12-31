param(
    [int]$DurationSec = 0,
    [int]$Fps = 60,
    [int]$BitrateMbps = 12,
    [switch]$NoHud,
    [switch]$UsbAdbOnly,
    [string]$OpenN3Dir = 'D:\OpenN3Display'
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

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
$headless = ($DurationSec -gt 0)

function Write-Info([string]$msg) {
    Write-Host "[N3-Privacy] $msg" -ForegroundColor Cyan
}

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

$dxgiCode = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class N3DxgiOutputInfo {
    public int OutputIndex;
    public string DeviceName;
    public string AdapterName;
    public uint VendorId;
    public bool IsPrimary;
    public int Width;
    public int Height;
    public int RefreshHz;
    public int Left;
    public int Top;
}

public static class N3DisplayHelper {
    [ComImport, Guid("770aae78-f26f-4dba-a829-253c83d1b387"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDXGIFactory1 {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        void EnumAdapters(); void MakeWindowAssociation(); void GetWindowAssociation(); void CreateSwapChain(); void CreateSoftwareAdapter();
        [PreserveSig] int EnumAdapters1(uint Adapter, out IDXGIAdapter1 ppAdapter);
        [PreserveSig] int IsCurrent();
    }

    [ComImport, Guid("29038f61-3839-4626-91fd-086879011a05"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDXGIAdapter1 {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        [PreserveSig] int EnumOutputs(uint Output, out IDXGIOutput ppOutput);
        [PreserveSig] int GetDesc(out DXGI_ADAPTER_DESC pDesc);
        [PreserveSig] int CheckInterfaceSupport();
        [PreserveSig] int GetDesc1(out DXGI_ADAPTER_DESC1 pDesc);
    }

    [ComImport, Guid("ae02eedb-c735-4690-8d52-5a8dc20213aa"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDXGIOutput {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        [PreserveSig] int GetDesc(out DXGI_OUTPUT_DESC pDesc);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DXGI_ADAPTER_DESC {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public long AdapterLuid;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public long AdapterLuid;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int left, top, right, bottom; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DXGI_OUTPUT_DESC {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        public RECT DesktopCoordinates;
        public int AttachedToDesktop;
        public int Rotation;
        public IntPtr Monitor;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MONITORINFO {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public int dmFields;
        public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }

    [DllImport("dxgi.dll", ExactSpelling = true)]
    static extern int CreateDXGIFactory1(ref Guid riid, out IDXGIFactory1 ppFactory);

    [DllImport("user32.dll")]
    static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwflags, IntPtr lParam);

    const int DM_PELSWIDTH = 0x00080000;
    const int DM_PELSHEIGHT = 0x00100000;
    const int DM_DISPLAYFREQUENCY = 0x00400000;

    public static N3DxgiOutputInfo[] GetDesktopOutputs() {
        var list = new List<N3DxgiOutputInfo>();
        Guid iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
        IDXGIFactory1 fac;
        int hr = CreateDXGIFactory1(ref iid, out fac);
        if (hr != 0) throw new Exception("CreateDXGIFactory1 failed: 0x" + hr.ToString("X8"));
        int deskIdx = 0;
        for (uint ai = 0; ; ai++) {
            IDXGIAdapter1 ad;
            if (fac.EnumAdapters1(ai, out ad) != 0 || ad == null) break;
            DXGI_ADAPTER_DESC1 adesc;
            ad.GetDesc1(out adesc);
            for (uint oi = 0; ; oi++) {
                IDXGIOutput o;
                if (ad.EnumOutputs(oi, out o) != 0 || o == null) break;
                DXGI_OUTPUT_DESC od;
                o.GetDesc(out od);
                if (od.AttachedToDesktop != 0) {
                    var mi = new MONITORINFO();
                    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
                    bool isPrimary = false;
                    if (od.Monitor != IntPtr.Zero && GetMonitorInfo(od.Monitor, ref mi)) {
                        isPrimary = (mi.dwFlags & 1u) != 0;
                    }
                    var dm = new DEVMODE();
                    dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
                    EnumDisplaySettings(od.DeviceName, -1, ref dm);
                    list.Add(new N3DxgiOutputInfo {
                        OutputIndex = deskIdx,
                        DeviceName = od.DeviceName,
                        AdapterName = adesc.Description,
                        VendorId = adesc.VendorId,
                        IsPrimary = isPrimary,
                        Width = dm.dmPelsWidth,
                        Height = dm.dmPelsHeight,
                        RefreshHz = dm.dmDisplayFrequency,
                        Left = od.DesktopCoordinates.left,
                        Top = od.DesktopCoordinates.top
                    });
                    deskIdx++;
                }
                Marshal.ReleaseComObject(o);
            }
            Marshal.ReleaseComObject(ad);
        }
        Marshal.ReleaseComObject(fac);
        return list.ToArray();
    }

    public static int SetResolution(string deviceName, int width, int height, int hz) {
        var dm = new DEVMODE();
        dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
        if (!EnumDisplaySettings(deviceName, -1, ref dm)) return -100;
        dm.dmPelsWidth = width;
        dm.dmPelsHeight = height;
        dm.dmDisplayFrequency = hz;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        return ChangeDisplaySettingsEx(deviceName, ref dm, IntPtr.Zero, 0, IntPtr.Zero);
    }
}
'@
Add-Type -TypeDefinition $dxgiCode

$didExtend = $false
$didModifyDevice = $false
$didForward = $false
$stockUiStopped = $false
$senderProc = $null
$serial = ''

try {
    foreach ($req in @($adb, $sender, $rxLocal, $rxManifest)) {
        if (-not (Test-Path -LiteralPath $req)) {
            throw "找不到必需文件：$req"
        }
    }

    # 1. Verify n3_video0_rx SHA-256
    $manifestLine = Get-Content -LiteralPath $rxManifest | Where-Object { $_ -match '\bn3_video0_rx$' } | Select-Object -First 1
    if (-not $manifestLine) { throw "Manifest 缺少 n3_video0_rx 条目" }
    $wantSha = (($manifestLine.Trim() -split '\s+')[0]).ToLower()
    $localSha = (Get-FileHash -LiteralPath $rxLocal -Algorithm SHA256).Hash.ToLower()
    if ($wantSha -ne $localSha) { throw "n3_video0_rx SHA-256 校验失败" }
    Write-Info "Receiver binary SHA-256 OK ($($wantSha.Substring(0,12)))"

    # 2. Switch Windows to Extend mode and wait for virtual secondary display
    Write-Info 'Enabling Extend mode for virtual 1080p display...'
    $didExtend = $true
    & DisplaySwitch.exe /extend
    $virtualOut = $null
    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        $outs = [N3DisplayHelper]::GetDesktopOutputs()
        $secondary = $outs | Where-Object { -not $_.IsPrimary }
        if ($secondary) {
            $pick = $secondary | Where-Object { $_.Width -eq 1920 -and $_.Height -eq 1080 } | Select-Object -First 1
            if (-not $pick) { $pick = $secondary | Select-Object -First 1 }
            $virtualOut = $pick
            break
        }
        Start-Sleep -Milliseconds 400
    }
    if (-not $virtualOut) {
        throw '未检测到扩展虚拟副屏，请确认设备管理器中的 Virtual Display Driver 状态为正常。'
    }

    if ($virtualOut.Width -ne 1920 -or $virtualOut.Height -ne 1080 -or $virtualOut.RefreshHz -ne $Fps) {
        Write-Info "Setting $($virtualOut.DeviceName) to 1920x1080@${Fps}Hz..."
        $rcMode = [N3DisplayHelper]::SetResolution($virtualOut.DeviceName, 1920, 1080, $Fps)
        Start-Sleep -Milliseconds 800
        $outs2 = [N3DisplayHelper]::GetDesktopOutputs()
        $refreshed = $outs2 | Where-Object { $_.DeviceName -eq $virtualOut.DeviceName } | Select-Object -First 1
        if ($refreshed) { $virtualOut = $refreshed }
        Write-Info "Mode change ret=$rcMode -> $($virtualOut.Width)x$($virtualOut.Height)@$($virtualOut.RefreshHz)Hz"
    }
    Write-Info "Selected virtual output=$($virtualOut.OutputIndex) ($($virtualOut.DeviceName), $($virtualOut.AdapterName), $($virtualOut.Width)x$($virtualOut.Height)@$($virtualOut.RefreshHz)Hz)"

    # 3. Verify connected DJI Goggles N3 (e3t_zv300) root ADB
    $devRes = Invoke-AdbRaw @('devices', '-l')
    if ($devRes.ExitCode -ne 0) { throw "adb devices 失败：$($devRes.Output)" }
    foreach ($line in ($devRes.Output -split "`r?`n")) {
        if ($line -match '^(\S+)\s+device\b.*product:e3t_zv300\b') {
            $serial = $Matches[1]
            break
        }
    }
    if (-not $serial) {
        throw "未在 ADB 上检测到 DJI Goggles N3（请确认眼镜已开机并连接数据线）。`n$($devRes.Output)"
    }
    $idRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'id; getprop ro.product.device')
    if ($idRes.ExitCode -ne 0 -or $idRes.Output -notmatch 'uid=0' -or $idRes.Output -notmatch 'e3t_zv300') {
        throw "目标设备不是已获 Root ADB 的 N3：$($idRes.Output)"
    }
    Write-Info "Connected: $serial (e3t_zv300, root ADB)"

    # 4. Sync receiver (zero /system or /vendor writes)
    $didModifyDevice = $true
    [void](Invoke-AdbRaw @('-s', $serial, 'shell', "mkdir -p $remoteDir && chcon -h u:object_r:system_data_file:s0 /data/local/tmp $remoteDir"))
    $remShaRes = Invoke-AdbRaw @('-s', $serial, 'shell', "sha256sum $remoteRx 2>/dev/null | cut -d' ' -f1")
    $remSha = if ($remShaRes.ExitCode -eq 0) { $remShaRes.Output.Trim().ToLower() } else { '' }
    if ($remSha -ne $wantSha) {
        Write-Info 'Pushing n3_video0_rx...'
        $pushRes = Invoke-AdbRaw @('-s', $serial, 'push', $rxLocal, $remoteRx)
        if ($pushRes.ExitCode -ne 0) { throw "adb push 失败：$($pushRes.Output)" }
        $chkRes = Invoke-AdbRaw @('-s', $serial, 'shell', "chmod 755 $remoteRx && chcon -h u:object_r:system_data_file:s0 $remoteRx && sha256sum $remoteRx")
        if ($chkRes.ExitCode -ne 0 -or $chkRes.Output.ToLower() -notmatch [regex]::Escape($wantSha)) {
            throw "眼镜端接收器校验失败：$($chkRes.Output)"
        }
    } else {
        [void](Invoke-AdbRaw @('-s', $serial, 'shell', "chmod 755 $remoteRx && chcon -h u:object_r:system_data_file:s0 $remoteRx"))
    }

    # 5. Stop previous receiver & stop stock DJI UI
    [void](Invoke-AdbRaw @('-s', $serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
    Start-Sleep -Milliseconds 300
    [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))

    Write-Info 'Stopping stock DJI UI...'
    $stockUiStopped = $true
    $stopRes = Invoke-AdbRaw @('-s', $serial, 'shell', 'setprop dji.glasses_service 0; rm -f /data/local/tmp/odji/glasses_start')
    if ($stopRes.ExitCode -ne 0) { throw "停止原厂 UI 失败：$($stopRes.Output)" }
    $stopped = $false
    $stopDeadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $stopDeadline) {
        $st = (Invoke-AdbRaw @('-s', $serial, 'shell', 'getprop init.svc.dji_glasses')).Output.Trim()
        $mb = (Invoke-AdbRaw @('-s', $serial, 'shell', 'grep -c 0x1c00 /proc/net/unix 2>/dev/null')).Output.Trim()
        if ($st -eq 'stopped' -and ($mb -eq '0' -or $mb -eq '')) {
            $stopped = $true
            break
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $stopped) { throw '等待原厂 UI 停止超时' }
    Start-Sleep -Seconds 1

    # 6. Launch receiver on goggles
    $hudFlag = if ($NoHud) { '' } else { ' --hud' }
    $launchCmd = "nohup $remoteRx --port $port --width 1920 --height 1080 --nframes 8 --max-queued 3$hudFlag > $remoteLog 2>&1 </dev/null &"
    $goRes = Invoke-AdbRaw @('-s', $serial, 'shell', $launchCmd)
    if ($goRes.ExitCode -ne 0) { throw "启动接收器失败：$($goRes.Output)" }

    $listenOk = $false
    $listenStart = Get-Date
    $listenDeadline = $listenStart.AddSeconds(12)
    while ((Get-Date) -lt $listenDeadline) {
        $tcpRes = Invoke-AdbRaw @('-s', $serial, 'shell', "grep -i ':$portHex .* 0A ' /proc/net/tcp /proc/net/tcp6 2>/dev/null")
        if ($tcpRes.ExitCode -eq 0 -and $tcpRes.Output) {
            $listenOk = $true
            break
        }
        if (((Get-Date) - $listenStart).TotalSeconds -ge 1.5) {
            $alive = (Invoke-AdbRaw @('-s', $serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')).Output
            if (-not $alive) {
                $tail = (Invoke-AdbRaw @('-s', $serial, 'shell', "tail -n 25 $remoteLog 2>&1")).Output
                throw "接收器异常退出：`n$tail"
            }
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $listenOk) { throw '等待眼镜 5572 端口监听超时' }

    # 7. Select transport (RNDIS preferred, USB ADB forward fallback)
    $targetHost = ''
    $transportLabel = ''
    if (-not $UsbAdbOnly) {
        & ping.exe -n 1 -w 500 $rndisHost >$null 2>&1
        if ($LASTEXITCODE -eq 0) {
            $targetHost = $rndisHost
            $transportLabel = 'RNDIS 低延迟'
        }
    }
    if (-not $targetHost) {
        $fwdRes = Invoke-AdbRaw @('-s', $serial, 'forward', "tcp:$port", "tcp:$port")
        if ($fwdRes.ExitCode -ne 0) { throw "ADB 端口转发失败：$($fwdRes.Output)" }
        $didForward = $true
        $targetHost = '127.0.0.1'
        $transportLabel = 'USB ADB 转发'
    }
    Write-Info "Transport: $transportLabel ($targetHost`:$port)"

    # 8. Start NVENC sender targeting virtual secondary display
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
        '--output', "$($virtualOut.OutputIndex)"
    )
    if ($headless) {
        $senderArgs += @('--duration', "$DurationSec")
        Write-Info "Smoke test: running sender for ${DurationSec}s on output $($virtualOut.OutputIndex)..."
        & $sender @senderArgs
        $ec = $LASTEXITCODE
        Write-Info "Sender exited with code $ec"
        if ($ec -ne 0) { throw "n3_dxgi_nvenc exited with code $ec" }
        return
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sender
    $psi.Arguments = ($senderArgs -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $senderProc = [System.Diagnostics.Process]::Start($psi)

    # 9. Show sleek fullscreen privacy overlay on primary physical screen ONLY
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
    $panel.Size = New-Object System.Drawing.Size(720, 310)
    $panel.Location = New-Object System.Drawing.Point(
        [int](($priBounds.Width - 720) / 2),
        [int](($priBounds.Height - 310) / 2)
    )
    $panel.BackColor = [System.Drawing.Color]::Transparent

    $statusLbl = New-Object System.Windows.Forms.Label
    $statusLbl.Text = '●  正在投屏至 DJI Goggles N3'
    $statusLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 24, [System.Drawing.FontStyle]::Bold)
    $statusLbl.ForeColor = [System.Drawing.Color]::FromArgb(243, 244, 246)
    $statusLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $statusLbl.Location = New-Object System.Drawing.Point(0, 10)
    $statusLbl.Size = New-Object System.Drawing.Size(720, 56)

    $infoLbl = New-Object System.Windows.Forms.Label
    $infoLbl.Text = "虚拟副屏 1920×1080  ·  $Fps fps  ·  $BitrateMbps Mbps  ·  $transportLabel"
    $infoLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12)
    $infoLbl.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
    $infoLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $infoLbl.Location = New-Object System.Drawing.Point(0, 74)
    $infoLbl.Size = New-Object System.Drawing.Size(720, 32)

    $tipLbl = New-Object System.Windows.Forms.Label
    $tipLbl.Text = "将视频或模拟器窗口拖到屏幕右侧，或按  Win + Shift + →  直接移入眼镜`n按  ESC  或点击左下方按钮可临时隐藏黑屏操作桌面（眼镜画面保持不断）"
    $tipLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5)
    $tipLbl.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
    $tipLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $tipLbl.Location = New-Object System.Drawing.Point(0, 126)
    $tipLbl.Size = New-Object System.Drawing.Size(720, 58)

    $btnHide = New-Object System.Windows.Forms.Button
    $btnHide.Text = '临时隐藏黑屏（操作桌面）'
    $btnHide.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11)
    $btnHide.Size = New-Object System.Drawing.Size(240, 48)
    $btnHide.Location = New-Object System.Drawing.Point(108, 214)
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
    $btnStop.Location = New-Object System.Drawing.Point(372, 214)
    $btnStop.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnStop.FlatAppearance.BorderSize = 0
    $btnStop.BackColor = [System.Drawing.Color]::FromArgb(196, 62, 62)
    $btnStop.ForeColor = [System.Drawing.Color]::White
    $btnStop.Cursor = [System.Windows.Forms.Cursors]::Hand

    $panel.Controls.AddRange(@($statusLbl, $infoLbl, $tipLbl, $btnHide, $btnStop))
    $blackForm.Controls.Add($panel)

    # Floating mini-bar shown while blackout is temporarily hidden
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
        if ($senderProc -and $senderProc.HasExited -and -not $script:userStopped) {
            $timer.Stop()
            $statusLbl.Text = '●  投屏连接已断开'
            $infoLbl.Text = "发送进程已退出（code $($senderProc.ExitCode)），请检查数据线后点击停止恢复"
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
    if ($didModifyDevice -and $serial) {
        Write-Info 'Stopping N3 receiver and restoring stock DJI UI...'
        try {
            [void](Invoke-AdbRaw @('-s', $serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
            Start-Sleep -Milliseconds 300
            [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))
        } catch {}
        if ($didForward) {
            try { [void](Invoke-AdbRaw @('-s', $serial, 'forward', '--remove', "tcp:$port")) } catch {}
        }
        if ($stockUiStopped) {
            try {
                [void](Invoke-AdbRaw @('-s', $serial, 'shell', 'setprop dji.glasses_service 1'))
                Start-Sleep -Seconds 1
                $ui = (Invoke-AdbRaw @('-s', $serial, 'shell', 'getprop init.svc.dji_glasses')).Output.Trim()
                Write-Info "Stock UI status: init.svc.dji_glasses=$ui"
            } catch {}
        }
    }
    if ($didExtend) {
        Write-Info 'Restoring laptop to single-screen mode (DisplaySwitch /internal)...'
        try { & DisplaySwitch.exe /internal } catch {}
    }
}
