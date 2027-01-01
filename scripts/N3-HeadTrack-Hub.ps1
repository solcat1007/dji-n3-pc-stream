param(
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [string]$GogglesHost = '192.168.60.2',
    [int]$HeadPort = 5573,
    [int]$StreamIpcPort = 5575,
    [string]$OpenTrackHost = '127.0.0.1',
    [int]$OpenTrackPort = 4242,
    [switch]$Simulate,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'N3StreamCommon.ps1')
. (Join-Path $PSScriptRoot 'N3ControllerCommon.ps1')
Initialize-N3Types
Initialize-N3ControllerTypes
[N3DesktopControl]::EnablePerMonitorDpiV2()

if (-not ('N3HeadMath' -as [type])) {
    $csHead = @'
using System;
using System.Collections.Generic;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public struct N3Euler {
    public double Yaw;
    public double Pitch;
    public double Roll;
}

public static class N3HeadMath {
    public static N3Euler QuatToEuler(float w, float x, float y, float z) {
        double sinr = 2.0 * (w * x + y * z);
        double cosr = 1.0 - 2.0 * (x * x + y * y);
        double roll = Math.Atan2(sinr, cosr) * (180.0 / Math.PI);

        double sinp = 2.0 * (w * y - z * x);
        if (sinp > 1.0) sinp = 1.0;
        if (sinp < -1.0) sinp = -1.0;
        double pitch = Math.Asin(sinp) * (180.0 / Math.PI);

        double siny = 2.0 * (w * z + x * y);
        double cosy = 1.0 - 2.0 * (y * y + z * z);
        double yaw = Math.Atan2(siny, cosy) * (180.0 / Math.PI);

        return new N3Euler { Yaw = yaw, Pitch = pitch, Roll = roll };
    }

    public static double Wrap180(double a) {
        double r = (a + 180.0) % 360.0;
        if (r < 0.0) r += 360.0;
        return r - 180.0;
    }

    public static double ApplyDeadzone(double val, double dz) {
        if (Math.Abs(val) <= dz) return 0.0;
        return val > 0 ? (val - dz) : (val + dz);
    }

    public static bool TryParseRecord(byte[] buf, int offset, out ushort kind, out uint counter, out uint us, out float w, out float x, out float y, out float z) {
        kind = 0; counter = 0; us = 0; w = 1; x = 0; y = 0; z = 0;
        if (buf == null || buf.Length - offset < 32) return false;
        if (buf[offset] != (byte)'N' || buf[offset + 1] != (byte)'3' || buf[offset + 2] != (byte)'H' || buf[offset + 3] != (byte)'T') return false;
        ushort ver = BitConverter.ToUInt16(buf, offset + 4);
        if (ver != 1) return false;
        kind = BitConverter.ToUInt16(buf, offset + 6);
        counter = BitConverter.ToUInt32(buf, offset + 8);
        us = BitConverter.ToUInt32(buf, offset + 12);
        w = BitConverter.ToSingle(buf, offset + 16);
        x = BitConverter.ToSingle(buf, offset + 20);
        y = BitConverter.ToSingle(buf, offset + 24);
        z = BitConverter.ToSingle(buf, offset + 28);
        return true;
    }

    public static void ProjectOffset(double deltaYawDeg, double deltaPitchDeg, double fovDeg, int screenW, int screenH, out int dx, out int dy) {
        double clampedYaw = Math.Max(-75.0, Math.Min(75.0, deltaYawDeg));
        double clampedPitch = Math.Max(-60.0, Math.Min(60.0, deltaPitchDeg));
        double halfFovRad = Math.Max(20.0, Math.Min(120.0, fovDeg)) * 0.5 * (Math.PI / 180.0);
        double focalPx = (screenW * 0.5) / Math.Tan(halfFovRad);
        dx = (int)Math.Round(-Math.Tan(clampedYaw * Math.PI / 180.0) * focalPx);
        dy = (int)Math.Round(Math.Tan(clampedPitch * Math.PI / 180.0) * focalPx);
        dx = Math.Max(-screenW * 2, Math.Min(screenW * 2, dx));
        dy = Math.Max(-screenH * 2, Math.Min(screenH * 2, dy));
    }

    public static byte[] BuildOpenTrackPacket(double yaw, double pitch, double roll) {
        byte[] pkt = new byte[48];
        Buffer.BlockCopy(BitConverter.GetBytes(yaw), 0, pkt, 24, 8);
        Buffer.BlockCopy(BitConverter.GetBytes(pitch), 0, pkt, 32, 8);
        Buffer.BlockCopy(BitConverter.GetBytes(roll), 0, pkt, 40, 8);
        return pkt;
    }
}

public sealed class N3HeadClient : IDisposable {
    readonly string _host;
    readonly int _port;
    readonly object _lock = new object();
    Thread _thread;
    volatile bool _stop;
    TcpClient _client;

    public bool Connected { get; private set; }
    public string StatusText { get; private set; }
    public double RawYaw { get; private set; }
    public double RawPitch { get; private set; }
    public double RawRoll { get; private set; }
    public double Hz { get; private set; }
    public long TotalPoses { get; private set; }

    public N3HeadClient(string host, int port) {
        _host = host;
        _port = port;
        StatusText = "未连接";
    }

    public void Start() {
        Stop();
        _stop = false;
        _thread = new Thread(Loop);
        _thread.IsBackground = true;
        _thread.Start();
    }

    public void Stop() {
        _stop = true;
        try { if (_client != null) _client.Close(); } catch { }
        if (_thread != null && _thread.IsAlive) _thread.Join(1200);
        Connected = false;
    }

    void Loop() {
        byte[] buf = new byte[1024];
        byte[] ping = new byte[] { 0x01 };
        int filled = 0;
        long rateCount = 0;
        long rateT0 = Environment.TickCount;
        long lastPing = 0;

        try {
            StatusText = "正在连接 " + _host + ":" + _port + "...";
            _client = new TcpClient();
            _client.NoDelay = true;
            _client.ReceiveTimeout = 2000;
            IAsyncResult ar = _client.BeginConnect(_host, _port, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(2000) || !_client.Connected) {
                StatusText = "无法连接 TCP " + _host + ":" + _port;
                return;
            }
            _client.EndConnect(ar);
            NetworkStream ns = _client.GetStream();
            Connected = true;
            StatusText = "已连接，等待陀螺仪数据...";
            ns.Write(ping, 0, 1);
            lastPing = Environment.TickCount;

            while (!_stop) {
                long now = Environment.TickCount;
                if (now - lastPing >= 900) {
                    try { ns.Write(ping, 0, 1); } catch { break; }
                    lastPing = now;
                }
                if (ns.DataAvailable) {
                    int n = ns.Read(buf, filled, buf.Length - filled);
                    if (n <= 0) break;
                    filled += n;
                    int pos = 0;
                    while (filled - pos >= 32) {
                        ushort kind; uint counter, us; float qw, qx, qy, qz;
                        if (!N3HeadMath.TryParseRecord(buf, pos, out kind, out counter, out us, out qw, out qx, out qy, out qz)) {
                            pos++;
                            continue;
                        }
                        pos += 32;
                        if (kind == 1) {
                            N3Euler e = N3HeadMath.QuatToEuler(qw, qx, qy, qz);
                            lock (_lock) {
                                RawYaw = e.Yaw;
                                RawPitch = e.Pitch;
                                RawRoll = e.Roll;
                                TotalPoses++;
                            }
                            rateCount++;
                            StatusText = "实时接收中";
                        } else if (kind == 2) {
                            if (counter == 1) StatusText = "传感器总线忙 (HEAD_BUSY)";
                            else if (counter == 2) StatusText = "暂未收到姿态数据";
                            else if (counter == 3) StatusText = "眼镜拒绝开启姿态流";
                        }
                    }
                    if (pos > 0) {
                        int rem = filled - pos;
                        if (rem > 0) Buffer.BlockCopy(buf, pos, buf, 0, rem);
                        filled = rem;
                    }
                } else {
                    Thread.Sleep(4);
                }

                if (now - rateT0 >= 1000) {
                    Hz = rateCount * 1000.0 / Math.Max(1, now - rateT0);
                    rateCount = 0;
                    rateT0 = now;
                }
            }
        } catch (Exception ex) {
            if (!_stop) StatusText = "连接中断: " + ex.Message;
        } finally {
            Connected = false;
            try { if (_client != null) _client.Close(); } catch { }
        }
    }

    public void Dispose() { Stop(); }
}

public static class N3Win32 {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    public static List<KeyValuePair<IntPtr, string>> ListVisibleWindows() {
        var res = new List<KeyValuePair<IntPtr, string>>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            if (!IsWindowVisible(h)) return true;
            int len = GetWindowTextLength(h);
            if (len <= 0) return true;
            StringBuilder sb = new StringBuilder(len + 1);
            GetWindowText(h, sb, sb.Capacity);
            string title = sb.ToString().Trim();
            if (title.Length > 0 && title != "Program Manager") {
                res.Add(new KeyValuePair<IntPtr, string>(h, title));
            }
            return true;
        }, IntPtr.Zero);
        return res;
    }
}
'@
    Add-Type -TypeDefinition $csHead
}

# ---- SelfTest mode (no hardware required) ----
if ($SelfTest) {
    $e0 = [N3HeadMath]::QuatToEuler(1, 0, 0, 0)
    if ([Math]::Abs($e0.Yaw) -gt 0.01 -or [Math]::Abs($e0.Pitch) -gt 0.01 -or [Math]::Abs($e0.Roll) -gt 0.01) {
        throw "Identity quaternion failed"
    }
    $s45 = [float][Math]::Sqrt(0.5)
    $e90 = [N3HeadMath]::QuatToEuler($s45, 0, 0, $s45)
    if ([Math]::Abs($e90.Yaw - 90.0) -gt 0.1) { throw "90deg yaw failed: $($e90.Yaw)" }

    $rec = New-Object byte[] 32
    [Text.Encoding]::ASCII.GetBytes('N3HT').CopyTo($rec, 0)
    [BitConverter]::GetBytes([uint16]1).CopyTo($rec, 4)
    [BitConverter]::GetBytes([uint16]1).CopyTo($rec, 6)
    [BitConverter]::GetBytes([uint32]42).CopyTo($rec, 8)
    [BitConverter]::GetBytes([uint32]123456).CopyTo($rec, 12)
    [BitConverter]::GetBytes([float]$s45).CopyTo($rec, 16)
    [BitConverter]::GetBytes([float]0).CopyTo($rec, 20)
    [BitConverter]::GetBytes([float]0).CopyTo($rec, 24)
    [BitConverter]::GetBytes([float]$s45).CopyTo($rec, 28)
    [uint16]$kind = 0; [uint32]$cnt = 0; [uint32]$us = 0; [float]$qw = 0; [float]$qx = 0; [float]$qy = 0; [float]$qz = 0
    if (-not [N3HeadMath]::TryParseRecord($rec, 0, [ref]$kind, [ref]$cnt, [ref]$us, [ref]$qw, [ref]$qx, [ref]$qy, [ref]$qz) -or $kind -ne 1 -or $cnt -ne 42) {
        throw "N3HT parse failed"
    }

    [int]$dx = 0; [int]$dy = 0
    [N3HeadMath]::ProjectOffset(20.0, 10.0, 70.0, 1920, 1080, [ref]$dx, [ref]$dy)
    if ($dx -ge 0 -or $dy -le 0) { throw "Projection sign wrong: dx=$dx dy=$dy" }

    # DUML v1 exact test vector from OpenN3Display/opendji/tools/duml/duml/frame.py
    $vecHex = '550e04662a1b112740076401349d'
    $dumlBytes = [N3DumlCodec]::EncodeFrame(0x2A, 0x1B, 0x2711, 0x40, 0x07, 0x64, [byte[]]@(0x01))
    $gotHex = [N3DumlCodec]::ToHex($dumlBytes)
    if ($gotHex -ne $vecHex) { throw "DUML encode mismatch: got=$gotHex want=$vecHex" }
    $bufList = New-Object 'System.Collections.Generic.List[byte]'
    $bufList.AddRange($dumlBytes)
    $df = New-Object N3DumlFrame
    if (-not [N3DumlCodec]::TryDecodeStream($bufList, [ref]$df) -or $df.CmdSet -ne 0x07 -or $df.CmdId -ne 0x64 -or $df.Seq -ne 0x2711) {
        throw "DUML decode failed"
    }

    # OpenTrack UDP loopback
    $udpRx = New-Object System.Net.Sockets.UdpClient(0)
    $udpPort = $udpRx.Client.LocalEndPoint.Port
    $udpRx.Client.ReceiveTimeout = 2000
    $udpTx = New-Object System.Net.Sockets.UdpClient
    $pkt = [N3HeadMath]::BuildOpenTrackPacket(15.5, -6.25, 2.0)
    [void]$udpTx.Send($pkt, $pkt.Length, '127.0.0.1', $udpPort)
    $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
    $got = $udpRx.Receive([ref]$ep)
    $udpTx.Close(); $udpRx.Close()
    if ($got.Length -ne 48) { throw "OpenTrack packet size mismatch" }

    # Unified input safe init/poll (no hardware required)
    $libusbPath = Join-Path $OpenN3Dir '_internal\libusb-1.0.dll'
    $inp = New-Object N3InputUnified($libusbPath)
    $st = $inp.Poll()
    $inp.Dispose()

    # Mouse yield guard check
    [N3DesktopControl]::ResetMouseGuard()
    if ([N3DesktopControl]::IsYieldingToPhysicalMouse()) { throw "MouseGuard should not be yielding after reset" }

    Write-Output "SELFTEST_OK | Euler90=$([Math]::Round($e90.Yaw,1)) | N3HT=OK | DUML_VEC=OK | Proj=(dx=$dx,dy=$dy) | OpenTrackUDP=48B_OK | MouseGuard=OK | ControllerPoll=$($st.SourceName)"
    exit 0
}

# ---- Interactive WinForms Widget & Controller Hub ----
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:useSim = [bool]$Simulate
$script:headClient = $null
$script:udpClient = New-Object System.Net.Sockets.UdpClient
$script:udpSent = 0
$script:libusbPath = Join-Path $OpenN3Dir '_internal\libusb-1.0.dll'
$script:inputUnified = New-Object N3InputUnified($script:libusbPath)
$script:inputUnified.Start()

$script:centerYaw = 0.0; $script:centerPitch = 0.0; $script:centerRoll = 0.0
$script:simYaw = 0.0; $script:simPitch = 0.0; $script:simRoll = 0.0
$script:smYaw = 0.0; $script:smPitch = 0.0; $script:smRoll = 0.0
$script:anchorYaw = 0.0; $script:anchorPitch = 0.0
$script:trimYaw = 0.0; $script:trimPitch = 0.0
$script:spatialMode = 'anchor'
$script:pinnedHwnd = [IntPtr]::Zero
$script:pinnedBaseRect = $null
$script:dragging = $false
$script:dragStartX = 0; $script:dragStartY = 0; $script:dragYaw0 = 0.0; $script:dragPitch0 = 0.0
$script:autoDemo = $false; $script:demoT = 0.0

# Controller interaction state (SAFE DEFAULT: mouse takeover starts OFF!)
$script:controlMode = 0 # 0=gaze-drag, 1=airmouse, 2=hybrid, 3=media, 4=off
$script:takeoverEnabled = $false
$script:prevBtnPri = $false; $script:prevBtnSec = $false; $script:prevBtnMode = $false
$script:prevBtnLock = $false; $script:prevBtnAux1 = $false; $script:prevBtnAux2 = $false
$script:prevAltSpace = $false
$script:altSpaceGrabHwnd = [IntPtr]::Zero
$script:altSpaceOffsetX = 0; $script:altSpaceOffsetY = 0
$script:lastLearnNotified = -1
$script:priDownTime = [DateTime]::MinValue
$script:grabbedHwnd = [IntPtr]::Zero
$script:grabWinOffsetX = 0; $script:grabWinOffsetY = 0
$script:curX = 960.0; $script:curY = 540.0
$script:mediaCooldown = 0
$script:toastTicks = 0
$script:uiTickDiv = 0

$script:headDeployedSerial = ''
$script:adbExe = Join-Path $OpenN3Dir 'bin\adb.exe'
$script:localHeadRx = Join-Path $OpenN3Dir 'bin\n3_head_rx'
$script:remoteHeadDir = '/data/local/tmp/odji'
$script:remoteHeadRx = '/data/local/tmp/odji/n3_head_rx'
$script:expectedHeadSha = '0a8f1ee41c90d907a89104cd344732b89899f0376a4713257ef5e08360bfe445'

function Send-StreamIpc([string]$msg) {
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($msg)
        [void]$script:udpClient.Send($bytes, $bytes.Length, '127.0.0.1', $StreamIpcPort)
    } catch {}
}

function Ensure-N3HeadRxRunning {
    if (-not (Test-Path -LiteralPath $script:adbExe) -or -not (Test-Path -LiteralPath $script:localHeadRx)) {
        return $null
    }
    try {
        $dev = Find-N3Device -AdbExe $script:adbExe
        $ser = $dev.Serial
        $localSha = (Get-FileHash -LiteralPath $script:localHeadRx -Algorithm SHA256).Hash.ToLower()
        if ($localSha -ne $script:expectedHeadSha) { return $null }
        [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'shell', "mkdir -p $($script:remoteHeadDir) && rm -f $($script:remoteHeadDir)/head_stop && chcon -h u:object_r:system_data_file:s0 /data/local/tmp $($script:remoteHeadDir)"))
        $remSha = (Invoke-AdbRaw $script:adbExe @('-s', $ser, 'shell', "sha256sum $($script:remoteHeadRx) 2>/dev/null | cut -d' ' -f1")).Output.Trim().ToLower()
        if ($remSha -ne $script:expectedHeadSha) {
            [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'push', $script:localHeadRx, $script:remoteHeadRx))
        }
        [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'shell', "chmod 755 $($script:remoteHeadRx) && chcon -h u:object_r:system_data_file:s0 $($script:remoteHeadRx)"))
        $running = (Invoke-AdbRaw $script:adbExe @('-s', $ser, 'shell', 'pgrep -x n3_head_rx 2>/dev/null')).Output.Trim()
        if (-not $running) {
            [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'shell', "nohup $($script:remoteHeadRx) > $($script:remoteHeadDir)/head_rx.stdout 2>&1 </dev/null &"))
            Start-Sleep -Milliseconds 600
        }
        $script:headDeployedSerial = $ser
        return $ser
    } catch { return $null }
}

function Stop-N3HeadRxGraceful {
    if ($script:headDeployedSerial -and (Test-Path -LiteralPath $script:adbExe)) {
        try { [void](Invoke-AdbRaw $script:adbExe @('-s', $script:headDeployedSerial, 'shell', "touch $($script:remoteHeadDir)/head_stop")) } catch {}
        $script:headDeployedSerial = ''
    }
}

function Try-ConnectLiveHead {
    if ($script:headClient) { $script:headClient.Dispose(); $script:headClient = $null }
    $ser = Ensure-N3HeadRxRunning
    $targetHost = $GogglesHost
    & ping.exe -n 1 -w 350 $GogglesHost >$null 2>&1
    if ($LASTEXITCODE -ne 0) {
        $targetHost = '127.0.0.1'
        if ($ser) { [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'forward', "tcp:$HeadPort", "tcp:$HeadPort")) }
    }
    $script:headClient = New-Object N3HeadClient($targetHost, $HeadPort)
    $script:headClient.Start()
}

function Get-TargetRect([int]$screenChoice) {
    $all = [System.Windows.Forms.Screen]::AllScreens
    if ($screenChoice -eq 1) {
        $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    } elseif ($screenChoice -eq 2) {
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    } else {
        $sec = $all | Where-Object { -not $_.Primary } | Select-Object -First 1
        $b = if ($sec) { $sec.Bounds } else { [System.Windows.Forms.Screen]::PrimaryScreen.Bounds }
    }
    $r = New-Object N3DesktopControl+RECT
    $r.Left = $b.Left; $r.Top = $b.Top; $r.Right = $b.Right; $r.Bottom = $b.Bottom
    return $r
}

# ---- Main Hub Form ----
$form = New-Object System.Windows.Forms.Form
$form.Text = 'N3 陀螺仪 & RC Motion 3 手柄控制中心'
$form.Size = New-Object System.Drawing.Size(840, 675)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.BackColor = [System.Drawing.Color]::FromArgb(14, 17, 23)
$form.ForeColor = [System.Drawing.Color]::FromArgb(235, 238, 242)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2)
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false

$hdrTitle = New-Object System.Windows.Forms.Label
$hdrTitle.Text = 'DJI Goggles N3  ·  陀螺仪与 RC Motion 3 手柄控制中心'
$hdrTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 13.5, [System.Drawing.FontStyle]::Bold)
$hdrTitle.Location = New-Object System.Drawing.Point(20, 12)
$hdrTitle.Size = New-Object System.Drawing.Size(580, 28)

$srcStatus = New-Object System.Windows.Forms.Label
$srcStatus.Text = '模式：模拟预览'
$srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
$srcStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$srcStatus.Location = New-Object System.Drawing.Point(590, 16)
$srcStatus.Size = New-Object System.Drawing.Size(222, 24)

# Artificial Horizon Dial
$dial = New-Object System.Windows.Forms.PictureBox
$dial.Location = New-Object System.Drawing.Point(20, 50)
$dial.Size = New-Object System.Drawing.Size(320, 250)
$dial.BackColor = [System.Drawing.Color]::FromArgb(22, 26, 34)
$dial.Cursor = [System.Windows.Forms.Cursors]::SizeAll

$dial.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $w = $dial.Width; $h = $dial.Height
    $cx = $w / 2.0; $cy = $h / 2.0 - 8
    $g.Clear([System.Drawing.Color]::FromArgb(20, 24, 32))
    $r = 90
    $clipPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $clipPath.AddEllipse([float]($cx - $r), [float]($cy - $r), [float]($r * 2), [float]($r * 2))
    $state = $g.Save()
    $g.SetClip($clipPath)
    $g.TranslateTransform([float]$cx, [float]$cy)
    $g.RotateTransform([float](-$script:smRoll))
    $pitchPx = [float]($script:smPitch * 2.0)
    $skyBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(35, 86, 145))
    $gndBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(92, 66, 42))
    $g.FillRectangle($skyBrush, -200, -200 + $pitchPx, 400, 200)
    $g.FillRectangle($gndBrush, -200, $pitchPx, 400, 200)
    $hzPen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
    $g.DrawLine($hzPen, -200, $pitchPx, 200, $pitchPx)
    $g.Restore($state)
    $bzPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(72, 82, 98), 2)
    $g.DrawEllipse($bzPen, [float]($cx - $r), [float]($cy - $r), [float]($r * 2), [float]($r * 2))
    $xhPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(245, 180, 50), 2)
    $g.DrawLine($xhPen, [float]($cx - 24), [float]$cy, [float]($cx - 8), [float]$cy)
    $g.DrawLine($xhPen, [float]($cx + 8), [float]$cy, [float]($cx + 24), [float]$cy)
    $g.DrawEllipse($xhPen, [float]($cx - 3), [float]($cy - 3), 6, 6)
    $barY = $h - 32
    $barPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 80, 96), 1)
    $g.DrawLine($barPen, 20, $barY, $w - 20, $barY)
    $yawX = [float]([Math]::Max(26, [Math]::Min($w - 26, $cx + ($script:smYaw / 90.0) * ($w * 0.5 - 26))))
    $yawBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(76, 195, 138))
    $g.FillRectangle($yawBrush, $yawX - 4, $barY - 6, 8, 12)
    $txtBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(225, 230, 238))
    $smallFont = New-Object System.Drawing.Font('Consolas', 9.2, [System.Drawing.FontStyle]::Bold)
    $g.DrawString(("YAW {0,6:F1}  PITCH {1,5:F1}  ROLL {2,5:F1}" -f $script:smYaw, $script:smPitch, $script:smRoll), $smallFont, $txtBrush, 16, $h - 22)
    $skyBrush.Dispose(); $gndBrush.Dispose(); $hzPen.Dispose(); $bzPen.Dispose(); $xhPen.Dispose()
    $barPen.Dispose(); $yawBrush.Dispose(); $txtBrush.Dispose(); $smallFont.Dispose(); $clipPath.Dispose()
})

$dial.Add_MouseDown({
    param($s, $e)
    if ($script:useSim -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:dragging = $true; $script:autoDemo = $false
        $script:dragStartX = $e.X; $script:dragStartY = $e.Y
        $script:dragYaw0 = $script:simYaw; $script:dragPitch0 = $script:simPitch
    }
})
$dial.Add_MouseMove({
    param($s, $e)
    if ($script:dragging -and $script:useSim) {
        $script:simYaw = [Math]::Max(-90, [Math]::Min(90, $script:dragYaw0 + ($e.X - $script:dragStartX) * 0.45))
        $script:simPitch = [Math]::Max(-50, [Math]::Min(50, $script:dragPitch0 - ($e.Y - $script:dragStartY) * 0.45))
    }
})
$dial.Add_MouseUp({ $script:dragging = $false })

# Source & calibration
$grpSource = New-Object System.Windows.Forms.GroupBox
$grpSource.Text = 'N3 陀螺仪数据源'
$grpSource.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpSource.Location = New-Object System.Drawing.Point(356, 48)
$grpSource.Size = New-Object System.Drawing.Size(456, 102)

$btnLive = New-Object System.Windows.Forms.Button
$btnLive.Text = '连接 N3 陀螺仪 (5573)'
$btnLive.Location = New-Object System.Drawing.Point(14, 26)
$btnLive.Size = New-Object System.Drawing.Size(206, 30)
$btnLive.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnLive.BackColor = [System.Drawing.Color]::FromArgb(35, 92, 72)
$btnLive.ForeColor = [System.Drawing.Color]::White

$btnSim = New-Object System.Windows.Forms.Button
$btnSim.Text = '模拟预览 (拖拽表盘)'
$btnSim.Location = New-Object System.Drawing.Point(234, 26)
$btnSim.Size = New-Object System.Drawing.Size(206, 30)
$btnSim.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnSim.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnSim.ForeColor = [System.Drawing.Color]::White

$btnCenter = New-Object System.Windows.Forms.Button
$btnCenter.Text = '一键回中 (Ctrl+Alt+Home)'
$btnCenter.Location = New-Object System.Drawing.Point(14, 62)
$btnCenter.Size = New-Object System.Drawing.Size(206, 28)
$btnCenter.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnCenter.BackColor = [System.Drawing.Color]::FromArgb(48, 66, 98)
$btnCenter.ForeColor = [System.Drawing.Color]::White

$btnDemo = New-Object System.Windows.Forms.Button
$btnDemo.Text = '自动转头演示'
$btnDemo.Location = New-Object System.Drawing.Point(234, 62)
$btnDemo.Size = New-Object System.Drawing.Size(206, 28)
$btnDemo.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnDemo.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnDemo.ForeColor = [System.Drawing.Color]::White

$grpSource.Controls.AddRange(@($btnLive, $btnSim, $btnCenter, $btnDemo))

# Spatial Canvas
$grpSpatial = New-Object System.Windows.Forms.GroupBox
$grpSpatial.Text = '空间画面锚定 / 3 屏环绕'
$grpSpatial.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpSpatial.Location = New-Object System.Drawing.Point(356, 158)
$grpSpatial.Size = New-Object System.Drawing.Size(456, 142)

$btnAnchor = New-Object System.Windows.Forms.Button
$btnAnchor.Text = '开启空间画布窗口'
$btnAnchor.Location = New-Object System.Drawing.Point(14, 26)
$btnAnchor.Size = New-Object System.Drawing.Size(206, 30)
$btnAnchor.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnAnchor.BackColor = [System.Drawing.Color]::FromArgb(52, 108, 172)
$btnAnchor.ForeColor = [System.Drawing.Color]::White

$btnPinHere = New-Object System.Windows.Forms.Button
$btnPinHere.Text = '定格当前视线 (Ctrl+Alt+P)'
$btnPinHere.Location = New-Object System.Drawing.Point(234, 26)
$btnPinHere.Size = New-Object System.Drawing.Size(206, 30)
$btnPinHere.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnPinHere.BackColor = [System.Drawing.Color]::FromArgb(72, 60, 128)
$btnPinHere.ForeColor = [System.Drawing.Color]::White

$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbMode.Location = New-Object System.Drawing.Point(14, 66)
$cmbMode.Size = New-Object System.Drawing.Size(206, 26)
[void]$cmbMode.Items.Add('空间锚定 (固定在空中)')
[void]$cmbMode.Items.Add('3 屏环绕 (左右转头切屏)')
[void]$cmbMode.Items.Add('自由随动 (轻微防抖)')
$cmbMode.SelectedIndex = 0

$chkReticle = New-Object System.Windows.Forms.CheckBox
$chkReticle.Text = '在眼镜内显示瞄准准星'
$chkReticle.Location = New-Object System.Drawing.Point(236, 68)
$chkReticle.Size = New-Object System.Drawing.Size(200, 22)
$chkReticle.Checked = $false

$cmbWin = New-Object System.Windows.Forms.ComboBox
$cmbWin.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbWin.Location = New-Object System.Drawing.Point(14, 102)
$cmbWin.Size = New-Object System.Drawing.Size(320, 26)

$btnPinWin = New-Object System.Windows.Forms.Button
$btnPinWin.Text = '绑定/解除'
$btnPinWin.Location = New-Object System.Drawing.Point(344, 100)
$btnPinWin.Size = New-Object System.Drawing.Size(96, 28)
$btnPinWin.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnPinWin.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnPinWin.ForeColor = [System.Drawing.Color]::White

$grpSpatial.Controls.AddRange(@($btnAnchor, $btnPinHere, $cmbMode, $chkReticle, $cmbWin, $btnPinWin))

# ---- NEW: RC Motion 3 & Unified Controller Panel ----
$grpCtrl = New-Object System.Windows.Forms.GroupBox
$grpCtrl.Text = '手柄控屏与窗口抓拖（RC Motion 3 DUML / XInput / WinMM）'
$grpCtrl.ForeColor = [System.Drawing.Color]::FromArgb(110, 220, 165)
$grpCtrl.Location = New-Object System.Drawing.Point(20, 310)
$grpCtrl.Size = New-Object System.Drawing.Size(792, 168)

$lblPad = New-Object System.Windows.Forms.Label
$lblPad.Text = '正在搜索 RC Motion 3 (2CA3:1021) / XInput / WinMM 手柄...'
$lblPad.ForeColor = [System.Drawing.Color]::FromArgb(215, 225, 235)
$lblPad.Location = New-Object System.Drawing.Point(16, 26)
$lblPad.Size = New-Object System.Drawing.Size(446, 22)

$btnLearnTrig = New-Object System.Windows.Forms.Button
$btnLearnTrig.Text = '自动识别扳机轴'
$btnLearnTrig.Location = New-Object System.Drawing.Point(472, 22)
$btnLearnTrig.Size = New-Object System.Drawing.Size(144, 28)
$btnLearnTrig.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnLearnTrig.BackColor = [System.Drawing.Color]::FromArgb(118, 76, 36)
$btnLearnTrig.ForeColor = [System.Drawing.Color]::White

$btnCalPad = New-Object System.Windows.Forms.Button
$btnCalPad.Text = '摇杆回中校准'
$btnCalPad.Location = New-Object System.Drawing.Point(626, 22)
$btnCalPad.Size = New-Object System.Drawing.Size(150, 28)
$btnCalPad.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnCalPad.BackColor = [System.Drawing.Color]::FromArgb(48, 66, 98)
$btnCalPad.ForeColor = [System.Drawing.Color]::White

$lblRaw = New-Object System.Windows.Forms.Label
$lblRaw.Text = 'RAW: A0=-- (Δ--)  A1=-- (Δ--)  A2=-- (Δ--)  |  Trig=--  |  Hz=--'
$lblRaw.Font = New-Object System.Drawing.Font('Consolas', 9.0)
$lblRaw.ForeColor = [System.Drawing.Color]::FromArgb(150, 175, 210)
$lblRaw.Location = New-Object System.Drawing.Point(16, 54)
$lblRaw.Size = New-Object System.Drawing.Size(760, 20)

$lblCMode = New-Object System.Windows.Forms.Label
$lblCMode.Text = '控制模式：'
$lblCMode.Location = New-Object System.Drawing.Point(16, 84)
$lblCMode.Size = New-Object System.Drawing.Size(74, 22)

$cmbCtrlMode = New-Object System.Windows.Forms.ComboBox
$cmbCtrlMode.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbCtrlMode.Location = New-Object System.Drawing.Point(90, 80)
$cmbCtrlMode.Size = New-Object System.Drawing.Size(230, 26)
[void]$cmbCtrlMode.Items.Add('头追瞄准 + 手柄抓拖（推荐）')
[void]$cmbCtrlMode.Items.Add('手柄空中鼠标（摇杆移动）')
[void]$cmbCtrlMode.Items.Add('混合精调（头追粗瞄+摇杆微调）')
[void]$cmbCtrlMode.Items.Add('影音看剧（播放/快进/音量/全屏）')
[void]$cmbCtrlMode.Items.Add('仅空间锚定（不接管鼠标）')
$cmbCtrlMode.SelectedIndex = 0

$lblTarget = New-Object System.Windows.Forms.Label
$lblTarget.Text = '目标屏幕：'
$lblTarget.Location = New-Object System.Drawing.Point(336, 84)
$lblTarget.Size = New-Object System.Drawing.Size(72, 22)

$cmbScreen = New-Object System.Windows.Forms.ComboBox
$cmbScreen.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbScreen.Location = New-Object System.Drawing.Point(408, 80)
$cmbScreen.Size = New-Object System.Drawing.Size(172, 26)
[void]$cmbScreen.Items.Add('自动跟随 N3 副屏')
[void]$cmbScreen.Items.Add('笔记本主屏幕')
[void]$cmbScreen.Items.Add('全桌面跨屏')
$cmbScreen.SelectedIndex = 0

$cmbAxisMap = New-Object System.Windows.Forms.ComboBox
$cmbAxisMap.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbAxisMap.Location = New-Object System.Drawing.Point(592, 80)
$cmbAxisMap.Size = New-Object System.Drawing.Size(184, 26)
[void]$cmbAxisMap.Items.Add('轴映射: A0=X A1=Y A2=扳机')
[void]$cmbAxisMap.Items.Add('轴映射: A0=X A2=Y A1=扳机')
[void]$cmbAxisMap.Items.Add('轴映射: A1=X A2=Y A0=扳机')
$cmbAxisMap.SelectedIndex = 0

$chkTakeover = New-Object System.Windows.Forms.CheckBox
$chkTakeover.Text = '启用手柄/头追控鼠（默认关，Ctrl+Alt+S 切换；动实体鼠标让位2.5s）'
$chkTakeover.Location = New-Object System.Drawing.Point(16, 118)
$chkTakeover.Size = New-Object System.Drawing.Size(420, 22)
$chkTakeover.Checked = $false

$btnThrowWin = New-Object System.Windows.Forms.Button
$btnThrowWin.Text = '把当前窗口丢进眼镜 (Ctrl+Alt+G)'
$btnThrowWin.Location = New-Object System.Drawing.Point(440, 114)
$btnThrowWin.Size = New-Object System.Drawing.Size(218, 28)
$btnThrowWin.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnThrowWin.BackColor = [System.Drawing.Color]::FromArgb(72, 60, 128)
$btnThrowWin.ForeColor = [System.Drawing.Color]::White

$btnWinUsb = New-Object System.Windows.Forms.Button
$btnWinUsb.Text = '配置手柄驱动'
$btnWinUsb.Location = New-Object System.Drawing.Point(668, 114)
$btnWinUsb.Size = New-Object System.Drawing.Size(108, 28)
$btnWinUsb.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnWinUsb.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnWinUsb.ForeColor = [System.Drawing.Color]::White

$lblCtrlHint = New-Object System.Windows.Forms.Label
$lblCtrlHint.Text = '抓拖：按住扳机 >0.18s 或按住 Alt+Space（免手柄可用！）移动即可整窗拖动；手柄 LB = 瞬时抓窗，RB = 丢进眼镜。'
$lblCtrlHint.ForeColor = [System.Drawing.Color]::FromArgb(148, 160, 178)
$lblCtrlHint.Location = New-Object System.Drawing.Point(16, 144)
$lblCtrlHint.Size = New-Object System.Drawing.Size(760, 18)

$grpCtrl.Controls.AddRange(@($lblPad, $btnLearnTrig, $btnCalPad, $lblRaw, $lblCMode, $cmbCtrlMode, $lblTarget, $cmbScreen, $cmbAxisMap, $chkTakeover, $btnThrowWin, $btnWinUsb, $lblCtrlHint))

# ---- Stream Projection Hot-Switch Panel (IPC UDP 5575) ----
$grpProj = New-Object System.Windows.Forms.GroupBox
$grpProj.Text = "投屏投影模式热切换（IPC 127.0.0.1:$StreamIpcPort）"
$grpProj.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpProj.Location = New-Object System.Drawing.Point(20, 488)
$grpProj.Size = New-Object System.Drawing.Size(456, 98)

$btnIpcExtPri = New-Object System.Windows.Forms.Button; $btnIpcExtPri.Text = '扩展防窥'
$btnIpcExt    = New-Object System.Windows.Forms.Button; $btnIpcExt.Text = '扩展普通'
$btnIpcClone  = New-Object System.Windows.Forms.Button; $btnIpcClone.Text = '复制同屏'
$btnIpcOnly2  = New-Object System.Windows.Forms.Button; $btnIpcOnly2.Text = '仅第二屏'
$btnIpcInt    = New-Object System.Windows.Forms.Button; $btnIpcInt.Text = '仅电脑屏'
$btnIpcPriv   = New-Object System.Windows.Forms.Button; $btnIpcPriv.Text = '黑屏遮罩开关'

$pbtns = @($btnIpcExtPri, $btnIpcExt, $btnIpcClone, $btnIpcOnly2, $btnIpcInt, $btnIpcPriv)
for ($i = 0; $i -lt $pbtns.Count; $i++) {
    $b = $pbtns[$i]
    $row = [Math]::Floor($i / 3); $col = $i % 3
    $b.Size = New-Object System.Drawing.Size(138, 30)
    $bx = [int](14 + $col * 145); $by = [int](26 + $row * 34)
    $b.Location = New-Object System.Drawing.Point($bx, $by)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.BackColor = if ($i -eq 3) { [System.Drawing.Color]::FromArgb(120, 82, 34) } else { [System.Drawing.Color]::FromArgb(36, 44, 58) }
    $b.ForeColor = [System.Drawing.Color]::White
}
$grpProj.Controls.AddRange($pbtns)

# ---- OpenTrack UDP Bridge ----
$grpOt = New-Object System.Windows.Forms.GroupBox
$grpOt.Text = 'OpenTrack 游戏头追 (UDP 4242)'
$grpOt.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpOt.Location = New-Object System.Drawing.Point(488, 488)
$grpOt.Size = New-Object System.Drawing.Size(324, 98)

$chkOt = New-Object System.Windows.Forms.CheckBox
$chkOt.Text = "启用转发 ($OpenTrackHost`:$OpenTrackPort)"
$chkOt.Location = New-Object System.Drawing.Point(14, 24)
$chkOt.Size = New-Object System.Drawing.Size(296, 22)

$chkFlipYaw = New-Object System.Windows.Forms.CheckBox; $chkFlipYaw.Text = '反 Yaw'; $chkFlipYaw.Location = New-Object System.Drawing.Point(14, 50); $chkFlipYaw.Size = New-Object System.Drawing.Size(80, 20)
$chkFlipPitch = New-Object System.Windows.Forms.CheckBox; $chkFlipPitch.Text = '反 Pitch'; $chkFlipPitch.Location = New-Object System.Drawing.Point(100, 50); $chkFlipPitch.Size = New-Object System.Drawing.Size(86, 20)
$chkFlipRoll = New-Object System.Windows.Forms.CheckBox; $chkFlipRoll.Text = '反 Roll'; $chkFlipRoll.Location = New-Object System.Drawing.Point(194, 50); $chkFlipRoll.Size = New-Object System.Drawing.Size(80, 20)

$lblOtStat = New-Object System.Windows.Forms.Label
$lblOtStat.Text = '已发送 UDP 包: 0'
$lblOtStat.ForeColor = [System.Drawing.Color]::FromArgb(145, 155, 170)
$lblOtStat.Location = New-Object System.Drawing.Point(14, 72)
$lblOtStat.Size = New-Object System.Drawing.Size(296, 18)

$grpOt.Controls.AddRange(@($chkOt, $chkFlipYaw, $chkFlipPitch, $chkFlipRoll, $lblOtStat))

$footer = New-Object System.Windows.Forms.Label
$footer.Text = "快捷热键：Ctrl+Alt+S 暂停/恢复手柄控鼠  ·  Ctrl+Alt+Home 回中  ·  Ctrl+Alt+P 定格视线  ·  Ctrl+Alt+G 把当前窗口丢进眼镜  ·  Ctrl+Alt+1/2/3/4/0 切投影模式"
$footer.ForeColor = [System.Drawing.Color]::FromArgb(135, 145, 160)
$footer.Location = New-Object System.Drawing.Point(20, 598)
$footer.Size = New-Object System.Drawing.Size(792, 24)

$form.Controls.AddRange(@($hdrTitle, $srcStatus, $dial, $grpSource, $grpSpatial, $grpCtrl, $grpProj, $grpOt, $footer))

# ---- Click-Through Gaze Reticle & OSD Toast ----
$reticle = New-Object System.Windows.Forms.Form
$reticle.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$reticle.Size = New-Object System.Drawing.Size(28, 28)
$reticle.BackColor = [System.Drawing.Color]::Magenta
$reticle.TransparencyKey = [System.Drawing.Color]::Magenta
$reticle.TopMost = $true
$reticle.ShowInTaskbar = $false
$reticle.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(245, 185, 50), 2)
    $g.DrawEllipse($pen, 3, 3, 22, 22)
    $br = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(76, 220, 150))
    $g.FillEllipse($br, 11, 11, 6, 6)
    $pen.Dispose(); $br.Dispose()
})
$reticle.Add_Shown({ [N3DesktopControl]::MakeClickThroughOverlay($reticle.Handle) })

$osd = New-Object System.Windows.Forms.Form
$osd.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$osd.Size = New-Object System.Drawing.Size(340, 48)
$osd.BackColor = [System.Drawing.Color]::FromArgb(16, 22, 30)
$osd.Opacity = 0.88
$osd.TopMost = $true
$osd.ShowInTaskbar = $false
$osdLbl = New-Object System.Windows.Forms.Label
$osdLbl.Dock = [System.Windows.Forms.DockStyle]::Fill
$osdLbl.ForeColor = [System.Drawing.Color]::White
$osdLbl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
$osdLbl.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$osd.Controls.Add($osdLbl)
$osd.Add_Shown({ [N3DesktopControl]::MakeClickThroughOverlay($osd.Handle) })

function Show-HubOsd([string]$text) {
    $tr = Get-TargetRect $cmbScreen.SelectedIndex
    $osd.Location = New-Object System.Drawing.Point([int]($tr.Left + ($tr.Right - $tr.Left - $osd.Width) / 2), [int]($tr.Top + 28))
    $osdLbl.Text = $text
    if (-not $osd.Visible) { $osd.Show() }
    $script:toastTicks = 90 # ~1.5s at 16ms
}

# ---- Spatial 3-Panel Arc Canvas Window ----
$canvas = New-Object System.Windows.Forms.Form
$canvas.Text = 'N3 空间画布 (3 屏环绕 / 空间锚定预览)'
$canvas.BackColor = [System.Drawing.Color]::FromArgb(8, 10, 14)
$canvas.Size = New-Object System.Drawing.Size(1280, 720)
$canvas.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$canvas.TopMost = $true

$cardLeft = New-Object System.Windows.Forms.Label
$cardLeft.Text = "左侧空间窗 (-35°)"
$cardLeft.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$cardLeft.ForeColor = [System.Drawing.Color]::White
$cardLeft.BackColor = [System.Drawing.Color]::FromArgb(24, 38, 58)
$cardLeft.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardLeft.Size = New-Object System.Drawing.Size(340, 260)

$cardCenter = New-Object System.Windows.Forms.Label
$cardCenter.Text = "正前方主空间屏 (0°)"
$cardCenter.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 16, [System.Drawing.FontStyle]::Bold)
$cardCenter.ForeColor = [System.Drawing.Color]::White
$cardCenter.BackColor = [System.Drawing.Color]::FromArgb(26, 62, 52)
$cardCenter.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardCenter.Size = New-Object System.Drawing.Size(480, 300)

$cardRight = New-Object System.Windows.Forms.Label
$cardRight.Text = "右侧空间窗 (+35°)"
$cardRight.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$cardRight.ForeColor = [System.Drawing.Color]::White
$cardRight.BackColor = [System.Drawing.Color]::FromArgb(56, 36, 68)
$cardRight.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardRight.Size = New-Object System.Drawing.Size(340, 260)

$canvas.Controls.AddRange(@($cardLeft, $cardCenter, $cardRight))
$canvas.Add_FormClosing({
    param($s, $e)
    if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
        $e.Cancel = $true; $canvas.Hide()
    }
})

# Populate window list
$script:winHandles = @()
function Refresh-WinList {
    $cmbWin.Items.Clear()
    [void]$cmbWin.Items.Add('（不绑定真实窗口，仅驱动空间画布）')
    $script:winHandles = @([IntPtr]::Zero)
    foreach ($kv in [N3Win32]::ListVisibleWindows()) {
        if ($kv.Value -eq $form.Text -or $kv.Value -eq $canvas.Text) { continue }
        [void]$cmbWin.Items.Add($kv.Value)
        $script:winHandles += $kv.Key
    }
    $cmbWin.SelectedIndex = 0
}
Refresh-WinList

$doCenter = {
    if ($script:useSim) {
        $script:simYaw = 0.0; $script:simPitch = 0.0; $script:simRoll = 0.0
    } elseif ($script:headClient) {
        $script:centerYaw = $script:headClient.RawYaw
        $script:centerPitch = $script:headClient.RawPitch
        $script:centerRoll = $script:headClient.RawRoll
    }
    $script:anchorYaw = 0.0; $script:anchorPitch = 0.0
    $script:trimYaw = 0.0; $script:trimPitch = 0.0
    Show-HubOsd '已回中'
}

$doAnchorHere = {
    $script:anchorYaw = $script:smYaw
    $script:anchorPitch = $script:smPitch
    Show-HubOsd '已定格到当前视线'
}

$doThrowWin = {
    $tr = Get-TargetRect $cmbScreen.SelectedIndex
    $excl = [IntPtr[]]@($form.Handle, $reticle.Handle, $osd.Handle, $canvas.Handle)
    if ([N3DesktopControl]::ThrowForegroundWindowToRect($tr, $excl)) {
        Show-HubOsd '已将窗口移入眼镜屏幕'
    } else {
        Show-HubOsd '未选中可移动窗口'
    }
}

# Wire buttons
$btnLive.Add_Click({ $script:useSim = $false; $script:autoDemo = $false; Try-ConnectLiveHead })
$btnSim.Add_Click({
    $script:useSim = $true
    if ($script:headClient) { $script:headClient.Dispose(); $script:headClient = $null }
    Stop-N3HeadRxGraceful
})
$btnCenter.Add_Click($doCenter)
$btnDemo.Add_Click({
    $script:useSim = $true; $script:autoDemo = -not $script:autoDemo
    $btnDemo.Text = if ($script:autoDemo) { '停止转头演示' } else { '自动转头演示' }
})
$btnPinHere.Add_Click($doAnchorHere)
$btnAnchor.Add_Click({
    if ($canvas.Visible) { $canvas.Hide(); $btnAnchor.Text = '开启空间画布窗口' }
    else {
        $sec = [System.Windows.Forms.Screen]::AllScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
        if ($sec) { $canvas.Bounds = $sec.Bounds }
        $canvas.Show(); $btnAnchor.Text = '关闭空间画布窗口'
    }
})
$cmbMode.Add_SelectedIndexChanged({
    $script:spatialMode = switch ($cmbMode.SelectedIndex) { 0 { 'anchor' } 1 { 'arc' } default { 'follow' } }
})
$cmbCtrlMode.Add_SelectedIndexChanged({
    $script:controlMode = $cmbCtrlMode.SelectedIndex
    $script:grabbedHwnd = [IntPtr]::Zero
    Show-HubOsd "控屏模式: $($cmbCtrlMode.SelectedItem)"
})
$cmbAxisMap.Add_SelectedIndexChanged({
    $script:inputUnified.Motion3.AxisMapMode = $cmbAxisMap.SelectedIndex
})
$chkTakeover.Add_CheckedChanged({
    $script:takeoverEnabled = $chkTakeover.Checked
    [N3DesktopControl]::ResetMouseGuard()
    if (-not $script:takeoverEnabled) { $script:grabbedHwnd = [IntPtr]::Zero }
})
$chkReticle.Add_CheckedChanged({
    if (-not $chkReticle.Checked) { $reticle.Hide() }
})
$btnLearnTrig.Add_Click({
    $script:lastLearnNotified = -1
    $script:inputUnified.Motion3.StartAutoLearnTrigger(4000)
    Show-HubOsd '请在 4 秒内扣动一次扳机...'
})
$btnCalPad.Add_Click({
    $script:inputUnified.Motion3.RecalibrateCenter()
    Show-HubOsd '手柄中心点已重新校准'
})
$btnThrowWin.Add_Click($doThrowWin)
$btnWinUsb.Add_Click({
    $inst = Join-Path $PSScriptRoot 'Install-Motion3-WinUsb.ps1'
    if (Test-Path -LiteralPath $inst) {
        Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$inst -Verb RunAs
    }
})
$btnIpcExtPri.Add_Click({ Send-StreamIpc 'MODE:extend-privacy'; Show-HubOsd '已请求：扩展防窥' })
$btnIpcExt.Add_Click({ Send-StreamIpc 'MODE:extend'; Show-HubOsd '已请求：扩展普通' })
$btnIpcClone.Add_Click({ Send-StreamIpc 'MODE:clone'; Show-HubOsd '已请求：复制同屏' })
$btnIpcOnly2.Add_Click({ Send-StreamIpc 'MODE:external'; Show-HubOsd '已请求：仅第二屏' })
$btnIpcInt.Add_Click({ Send-StreamIpc 'MODE:internal'; Show-HubOsd '已请求：仅电脑屏' })
$btnIpcPriv.Add_Click({ Send-StreamIpc 'PRIVACY:toggle'; Show-HubOsd '已切换黑屏遮罩' })

$btnPinWin.Add_Click({
    if ($script:pinnedHwnd -ne [IntPtr]::Zero) {
        $script:pinnedHwnd = [IntPtr]::Zero; $script:pinnedBaseRect = $null; $btnPinWin.Text = '绑定/解除'; return
    }
    $idx = $cmbWin.SelectedIndex
    if ($idx -gt 0 -and $idx -lt $script:winHandles.Count) {
        $h = $script:winHandles[$idx]
        $rect = New-Object N3Win32+RECT
        if ([N3Win32]::GetWindowRect($h, [ref]$rect)) {
            $script:pinnedHwnd = $h; $script:pinnedBaseRect = $rect; $btnPinWin.Text = '已绑定(点解)'
        }
    }
})

if (-not $script:useSim) { Try-ConnectLiveHead }

# ---- 16ms (~60 Hz) Control & Telemetry Timer ----
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 16
$script:hkPrev = @{}
function Test-Hk([string]$k, [bool]$p) { $prev = [bool]$script:hkPrev[$k]; $script:hkPrev[$k] = $p; return ($p -and -not $prev) }

$timer.Add_Tick({
    # Toast fade countdown
    if ($script:toastTicks -gt 0) {
        $script:toastTicks--
        if ($script:toastTicks -eq 0 -and $osd.Visible) { $osd.Hide() }
    }
    if ($script:mediaCooldown -gt 0) { $script:mediaCooldown-- }

    # Global hotkeys
    $ctrl = ([N3Win32]::GetAsyncKeyState(0x11) -band 0x8000) -ne 0
    $alt = ([N3Win32]::GetAsyncKeyState(0x12) -band 0x8000) -ne 0
    $space = ([N3Win32]::GetAsyncKeyState(0x20) -band 0x8000) -ne 0
    if ($ctrl -and $alt) {
        if (Test-Hk 'HOME' (([N3Win32]::GetAsyncKeyState(0x24) -band 0x8000) -ne 0)) { & $doCenter }
        if (Test-Hk 'P' (([N3Win32]::GetAsyncKeyState(0x50) -band 0x8000) -ne 0)) { & $doAnchorHere }
        if (Test-Hk 'G' (([N3Win32]::GetAsyncKeyState(0x47) -band 0x8000) -ne 0)) { & $doThrowWin }
        if (Test-Hk 'S' (([N3Win32]::GetAsyncKeyState(0x53) -band 0x8000) -ne 0)) {
            $chkTakeover.Checked = -not $chkTakeover.Checked
            Show-HubOsd ($(if ($chkTakeover.Checked) { '已开启手柄/头追控鼠' } else { '已关闭手柄/头追控鼠' }))
        }
    } else { $script:hkPrev = @{} }

    # Keyboard grab-and-drag assist: hold Alt+Space to drag ANY window under the physical cursor!
    $altSpaceNow = ($alt -and $space -and -not $ctrl)
    if ($altSpaceNow -and -not $script:prevAltSpace) {
        $ptNow = New-Object N3DesktopControl+POINT
        if ([N3DesktopControl]::GetCursorPos([ref]$ptNow)) {
            $exclKb = [IntPtr[]]@($form.Handle, $reticle.Handle, $osd.Handle, $canvas.Handle)
            $origKb = New-Object N3DesktopControl+RECT
            $ghKb = [N3DesktopControl]::GrabWindowAtPoint($ptNow.X, $ptNow.Y, $exclKb, [ref]$origKb)
            if ($ghKb -ne [IntPtr]::Zero) {
                $script:altSpaceGrabHwnd = $ghKb
                $script:altSpaceOffsetX = $origKb.Left - $ptNow.X
                $script:altSpaceOffsetY = $origKb.Top - $ptNow.Y
                Show-HubOsd 'Alt+Space 已抓住窗口'
            }
        }
    } elseif ($altSpaceNow -and $script:altSpaceGrabHwnd -ne [IntPtr]::Zero) {
        $ptNow = New-Object N3DesktopControl+POINT
        if ([N3DesktopControl]::GetCursorPos([ref]$ptNow)) {
            [void][N3DesktopControl]::DragGrabbedWindow($script:altSpaceGrabHwnd, $ptNow.X + $script:altSpaceOffsetX, $ptNow.Y + $script:altSpaceOffsetY)
        }
    } elseif (-not $altSpaceNow -and $script:prevAltSpace -and $script:altSpaceGrabHwnd -ne [IntPtr]::Zero) {
        $script:altSpaceGrabHwnd = [IntPtr]::Zero
        Show-HubOsd '已放置窗口'
    }
    $script:prevAltSpace = $altSpaceNow

    # 1. Sample head pose
    $rawY = 0.0; $rawP = 0.0; $rawR = 0.0
    if ($script:useSim) {
        if ($script:autoDemo) {
            $script:demoT += 0.025
            $script:simYaw = [Math]::Sin($script:demoT) * 28.0
            $script:simPitch = [Math]::Sin($script:demoT * 0.7) * 12.0
            $script:simRoll = [Math]::Sin($script:demoT * 0.5) * 6.0
        }
        $rawY = $script:simYaw; $rawP = $script:simPitch; $rawR = $script:simRoll
    } elseif ($script:headClient) {
        $rawY = [N3HeadMath]::Wrap180($script:headClient.RawYaw - $script:centerYaw)
        $rawP = [N3HeadMath]::Wrap180($script:headClient.RawPitch - $script:centerPitch)
        $rawR = [N3HeadMath]::Wrap180($script:headClient.RawRoll - $script:centerRoll)
    }
    if ($chkFlipYaw.Checked) { $rawY = -$rawY }
    if ($chkFlipPitch.Checked) { $rawP = -$rawP }
    if ($chkFlipRoll.Checked) { $rawR = -$rawR }

    $alpha = 0.32
    $script:smYaw = $script:smYaw + $alpha * ([N3HeadMath]::ApplyDeadzone($rawY, 0.25) - $script:smYaw)
    $script:smPitch = $script:smPitch + $alpha * ([N3HeadMath]::ApplyDeadzone($rawP, 0.25) - $script:smPitch)
    $script:smRoll = $script:smRoll + $alpha * ([N3HeadMath]::ApplyDeadzone($rawR, 0.25) - $script:smRoll)

    # 2. Poll unified controller (Motion 3 DUML -> XInput -> WinMM)
    $ps = $script:inputUnified.Poll()
    $priEdge = ($ps.BtnPrimary -and -not $script:prevBtnPri)
    $priRel  = (-not $ps.BtnPrimary -and $script:prevBtnPri)
    $secEdge = ($ps.BtnSecondary -and -not $script:prevBtnSec)
    $modeEdge = ($ps.BtnMode -and -not $script:prevBtnMode)
    $lockEdge = ($ps.BtnLock -and -not $script:prevBtnLock)
    $aux1Edge = ($ps.BtnAux1 -and -not $script:prevBtnAux1)
    $aux2Edge = ($ps.BtnAux2 -and -not $script:prevBtnAux2)

    if ($modeEdge) { $cmbCtrlMode.SelectedIndex = ($cmbCtrlMode.SelectedIndex + 1) % 5 }
    if ($lockEdge) { & $doCenter }
    if ($aux2Edge) { & $doThrowWin }

    # Notify when auto-learn trigger finishes
    $learned = $script:inputUnified.Motion3.LastLearnedTriggerAxis
    if ($learned -ge 0 -and -not $script:inputUnified.Motion3.IsLearningTrigger -and $learned -ne $script:lastLearnNotified) {
        $script:lastLearnNotified = $learned
        $cmbAxisMap.SelectedIndex = switch ($learned) { 2 { 0 } 1 { 1 } default { 2 } }
        Show-HubOsd "已自动锁定扳机轴：A$learned"
    }

    # 3. Execute Desktop Control
    $tr = Get-TargetRect $cmbScreen.SelectedIndex
    $tw = [Math]::Max(320, $tr.Right - $tr.Left)
    $th = [Math]::Max(240, $tr.Bottom - $tr.Top)
    $excl = [IntPtr[]]@($form.Handle, $reticle.Handle, $osd.Handle, $canvas.Handle)

    if ($script:takeoverEnabled -and $script:controlMode -ne 4) {
        if ($script:controlMode -eq 3 -and $ps.Connected) {
            # Media / Video mode
            if ($priEdge) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_MEDIA_PLAY_PAUSE); Show-HubOsd '播放 / 暂停' }
            if ($secEdge) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_F); Show-HubOsd '全屏切换 (F)' }
            if ($script:mediaCooldown -eq 0) {
                if ($ps.StickX -gt 0.55) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_RIGHT); $script:mediaCooldown = 12 }
                elseif ($ps.StickX -lt -0.55) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_LEFT); $script:mediaCooldown = 12 }
                elseif ($ps.StickY -lt -0.55) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_VOLUME_UP); $script:mediaCooldown = 10 }
                elseif ($ps.StickY -gt 0.55) { [N3DesktopControl]::SendKey([N3DesktopControl]::VK_VOLUME_DOWN); $script:mediaCooldown = 10 }
            }
        } elseif ($ps.Connected -or $script:controlMode -in @(0, 2)) {
            # Compute target cursor coordinate
            if ($script:controlMode -eq 0) {
                $gx = $tr.Left + $tw * 0.5 + ($script:smYaw / 38.0) * ($tw * 0.5)
                $gy = $tr.Top  + $th * 0.5 - ($script:smPitch / 26.0) * ($th * 0.5)
                $script:curX = [Math]::Max($tr.Left, [Math]::Min($tr.Right - 1, $gx))
                $script:curY = [Math]::Max($tr.Top,  [Math]::Min($tr.Bottom - 1, $gy))
            } elseif ($script:controlMode -eq 1) {
                $speed = 18.0
                $script:curX = [Math]::Max($tr.Left, [Math]::Min($tr.Right - 1, $script:curX + $ps.StickX * $speed))
                $script:curY = [Math]::Max($tr.Top,  [Math]::Min($tr.Bottom - 1, $script:curY + $ps.StickY * $speed))
            } elseif ($script:controlMode -eq 2) {
                $script:trimYaw = [Math]::Max(-40, [Math]::Min(40, $script:trimYaw + $ps.StickX * 0.6))
                $script:trimPitch = [Math]::Max(-28, [Math]::Min(28, $script:trimPitch - $ps.StickY * 0.5))
                $gx = $tr.Left + $tw * 0.5 + (($script:smYaw + $script:trimYaw) / 38.0) * ($tw * 0.5)
                $gy = $tr.Top  + $th * 0.5 - (($script:smPitch + $script:trimPitch) / 26.0) * ($th * 0.5)
                $script:curX = [Math]::Max($tr.Left, [Math]::Min($tr.Right - 1, $gx))
                $script:curY = [Math]::Max($tr.Top,  [Math]::Min($tr.Bottom - 1, $gy))
            }

            $ix = [int][Math]::Round($script:curX)
            $iy = [int][Math]::Round($script:curY)

            $moved = $false
            if ($ps.Connected -and (($script:headClient -and $script:headClient.Connected) -or $script:useSim -or $script:controlMode -eq 1)) {
                $moved = [N3DesktopControl]::MoveCursorSafe($ix, $iy, $tr)
            }
            if ($chkReticle.Checked) {
                $reticle.Location = New-Object System.Drawing.Point([int]($ix - 14), [int]($iy - 14))
                if (-not $reticle.Visible) { $reticle.Show() }
            }

            # Instant 0ms grab with LB (BtnAux1) on XInput/WinMM
            if ($aux1Edge -and $script:grabbedHwnd -eq [IntPtr]::Zero) {
                $origR = New-Object N3DesktopControl+RECT
                $gh = [N3DesktopControl]::GrabWindowAtPoint($ix, $iy, $excl, [ref]$origR)
                if ($gh -ne [IntPtr]::Zero) {
                    $script:grabbedHwnd = $gh
                    $script:grabWinOffsetX = $origR.Left - $ix
                    $script:grabWinOffsetY = $origR.Top - $iy
                    Show-HubOsd 'LB 已抓住窗口'
                }
            } elseif (-not $ps.BtnAux1 -and $script:prevBtnAux1 -and $script:grabbedHwnd -ne [IntPtr]::Zero -and -not $ps.BtnPrimary) {
                $script:grabbedHwnd = [IntPtr]::Zero
                Show-HubOsd '已放置窗口'
            }

            # Trigger click vs hold-to-grab-and-drag ANY window (modes 0, 1, 2)
            if ($priEdge) {
                $script:priDownTime = Get-Date
            } elseif ($ps.BtnPrimary) {
                $heldMs = ((Get-Date) - $script:priDownTime).TotalMilliseconds
                if ($heldMs -ge 180 -and $script:grabbedHwnd -eq [IntPtr]::Zero) {
                    $origR = New-Object N3DesktopControl+RECT
                    $gh = [N3DesktopControl]::GrabWindowAtPoint($ix, $iy, $excl, [ref]$origR)
                    if ($gh -ne [IntPtr]::Zero) {
                        $script:grabbedHwnd = $gh
                        $script:grabWinOffsetX = $origR.Left - $ix
                        $script:grabWinOffsetY = $origR.Top - $iy
                        Show-HubOsd '已抓住窗口 — 移动并松手放置'
                    }
                }
                if ($script:grabbedHwnd -ne [IntPtr]::Zero -and $moved) {
                    [void][N3DesktopControl]::DragGrabbedWindow($script:grabbedHwnd, $ix + $script:grabWinOffsetX, $iy + $script:grabWinOffsetY)
                }
            } elseif ($priRel) {
                $heldMs = ((Get-Date) - $script:priDownTime).TotalMilliseconds
                if ($script:grabbedHwnd -ne [IntPtr]::Zero) {
                    $script:grabbedHwnd = [IntPtr]::Zero
                    Show-HubOsd '已放置窗口'
                } elseif ($heldMs -lt 180) {
                    [N3DesktopControl]::MouseLeftClick()
                }
            }

            if ($secEdge) { [N3DesktopControl]::MouseRightClick() }
            if ($ps.WheelDelta -ne 0) { [N3DesktopControl]::MouseWheel($ps.WheelDelta * 120) }
        }
    }

    $script:prevBtnPri = $ps.BtnPrimary
    $script:prevBtnSec = $ps.BtnSecondary
    $script:prevBtnMode = $ps.BtnMode
    $script:prevBtnLock = $ps.BtnLock
    $script:prevBtnAux1 = $ps.BtnAux1
    $script:prevBtnAux2 = $ps.BtnAux2

    # 4. Update UI (~30 Hz by dividing 2)
    $script:uiTickDiv++
    if ($script:uiTickDiv -ge 2) {
        $script:uiTickDiv = 0
        if ($script:useSim) {
            $srcStatus.Text = '模式：模拟预览'
            $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(240, 182, 74)
        } elseif ($script:headClient -and $script:headClient.Connected) {
            $srcStatus.Text = ("N3 实时: {0:F0} Hz" -f $script:headClient.Hz)
            $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
        } elseif ($script:headClient) {
            $srcStatus.Text = $script:headClient.StatusText
            $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
        }

        if ($ps.Connected) {
            $yieldStr = if ([N3DesktopControl]::IsYieldingToPhysicalMouse()) { ' [实体鼠标优先让位中]' } elseif ($script:inputUnified.Motion3.IsLearningTrigger) { ' [请扣动一次扳机...]' } else { '' }
            $batStr = if ($ps.BatteryPct -ge 0) { " | 电量 $($ps.BatteryPct)%" } else { '' }
            $lblPad.Text = "已连接：$($ps.SourceName)$batStr$yieldStr  |  摇杆: ({0:+0.00;-0.00}, {1:+0.00;-0.00})  |  扳机: {2:P0}" -f $ps.StickX, $ps.StickY, $ps.Trigger
            $lblPad.ForeColor = if ([N3DesktopControl]::IsYieldingToPhysicalMouse()) { [System.Drawing.Color]::FromArgb(245, 185, 70) } else { [System.Drawing.Color]::FromArgb(76, 195, 138) }
            $pushStr = if ($ps.LastPushSummary) { $ps.LastPushSummary } else { '无' }
            $lblRaw.Text = "RAW: A0=$($ps.RawAxis0)($('{0:+0;-0;0}' -f $ps.Delta0))  A1=$($ps.RawAxis1)($('{0:+0;-0;0}' -f $ps.Delta1))  A2=$($ps.RawAxis2)($('{0:+0;-0;0}' -f $ps.Delta2))  |  $('{0:F1}' -f $ps.SampleHz) Hz  |  附加: $pushStr"
        } else {
            $lblPad.Text = $ps.StatusText
            $lblPad.ForeColor = [System.Drawing.Color]::FromArgb(200, 170, 110)
            $lblRaw.Text = 'RAW: A0=--  A1=--  A2=--  |  若刚插上手柄请等待 1 秒或点右下「配置手柄驱动」'
        }

        $dial.Invalidate()

        if ($chkOt.Checked) {
            try {
                $pkt = [N3HeadMath]::BuildOpenTrackPacket($script:smYaw, $script:smPitch, $script:smRoll)
                [void]$script:udpClient.Send($pkt, $pkt.Length, $OpenTrackHost, $OpenTrackPort)
                $script:udpSent++
                $lblOtStat.Text = "已发送 UDP 包: $($script:udpSent) → $OpenTrackHost`:$OpenTrackPort"
            } catch {
                $lblOtStat.Text = "UDP 错误: $($_.Exception.Message)"
            }
        }

        $dYaw = if ($script:spatialMode -eq 'follow') { $script:smYaw * 0.12 - $script:trimYaw } else { ($script:smYaw - $script:anchorYaw) - $script:trimYaw }
        $dPitch = if ($script:spatialMode -eq 'follow') { $script:smPitch * 0.12 - $script:trimPitch } else { ($script:smPitch - $script:anchorPitch) - $script:trimPitch }

        if ($canvas.Visible) {
            $cw = $canvas.ClientSize.Width; $ch = $canvas.ClientSize.Height
            [int]$dx = 0; [int]$dy = 0
            [N3HeadMath]::ProjectOffset($dYaw, $dPitch, 70.0, $cw, $ch, [ref]$dx, [ref]$dy)
            $cardCenter.Location = New-Object System.Drawing.Point([int](($cw - $cardCenter.Width) / 2 + $dx), [int](($ch - $cardCenter.Height) / 2 + $dy))
            $cardCenter.Text = ("正前方主空间屏 (0°)`n`n模式: {0}`n偏移: X={1} px  Y={2} px" -f $script:spatialMode, $dx, $dy)
            if ($script:spatialMode -eq 'arc') {
                [int]$lx = 0; [int]$ly = 0; [int]$rx = 0; [int]$ry = 0
                [N3HeadMath]::ProjectOffset($dYaw + 35.0, $dPitch, 70.0, $cw, $ch, [ref]$lx, [ref]$ly)
                [N3HeadMath]::ProjectOffset($dYaw - 35.0, $dPitch, 70.0, $cw, $ch, [ref]$rx, [ref]$ry)
                $cardLeft.Visible = $true; $cardRight.Visible = $true
                $cardLeft.Location = New-Object System.Drawing.Point([int](($cw - $cardLeft.Width) / 2 + $lx), [int](($ch - $cardLeft.Height) / 2 + $ly))
                $cardRight.Location = New-Object System.Drawing.Point([int](($cw - $cardRight.Width) / 2 + $rx), [int](($ch - $cardRight.Height) / 2 + $ry))
                $cardLeft.Text = ("左侧空间窗 (-35°)`n`nYaw: {0:F1}°`nPitch: {1:F1}°" -f $script:smYaw, $script:smPitch)
                $cardRight.Text = ("右侧空间窗 (+35°)`n`n时间: {0}`n手柄: {1}" -f (Get-Date -Format 'HH:mm:ss'), $ps.SourceName)
            } else { $cardLeft.Visible = $false; $cardRight.Visible = $false }
        }

        if ($script:pinnedHwnd -ne [IntPtr]::Zero -and $script:pinnedBaseRect) {
            [int]$wx = 0; [int]$wy = 0
            [N3HeadMath]::ProjectOffset($dYaw, $dPitch, 70.0, 1920, 1080, [ref]$wx, [ref]$wy)
            [void][N3Win32]::SetWindowPos($script:pinnedHwnd, [IntPtr]::Zero, $script:pinnedBaseRect.Left + $wx, $script:pinnedBaseRect.Top + $wy, 0, 0, 0x0015)
        }
    }
})
$timer.Start()

$form.Add_FormClosed({
    $timer.Stop()
    if ($script:inputUnified) { $script:inputUnified.Dispose() }
    if ($script:headClient) { $script:headClient.Dispose() }
    Stop-N3HeadRxGraceful
    if ($script:udpClient) { $script:udpClient.Close() }
    $reticle.Dispose(); $osd.Dispose(); $canvas.Dispose()
})

[System.Windows.Forms.Application]::Run($form)
