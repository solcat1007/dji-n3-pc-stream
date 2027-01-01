param(
    [string]$OpenN3Dir = 'D:\OpenN3Display',
    [string]$GogglesHost = '192.168.60.2',
    [int]$HeadPort = 5573,
    [string]$OpenTrackHost = '127.0.0.1',
    [int]$OpenTrackPort = 4242,
    [switch]$Simulate,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'N3StreamCommon.ps1')
Initialize-N3Types

if (-not ('N3HeadMath' -as [type])) {
    $csHead = @'
using System;
using System.Collections.Generic;
using System.Net;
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
    // Same convention as OpenN3Display head_tracker.py: right, up, right-ear-down are positive.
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

    // Parse one 32-byte N3HT v1 record ("<4sHHII4f")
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

    // Perspective projection offset in pixels for pinning content in space.
    // Looking RIGHT (+yaw) shifts anchored content LEFT (-dx).
    // Looking UP (+pitch) shifts anchored content DOWN (+dy).
    public static void ProjectOffset(double deltaYawDeg, double deltaPitchDeg, double fovDeg, int screenW, int screenH, out int dx, out int dy) {
        double clampedYaw = Math.Max(-75.0, Math.Min(75.0, deltaYawDeg));
        double clampedPitch = Math.Max(-60.0, Math.Min(60.0, deltaPitchDeg));
        double halfFovRad = Math.Max(20.0, Math.Min(120.0, fovDeg)) * 0.5 * (Math.PI / 180.0);
        double focalPx = (screenW * 0.5) / Math.Tan(halfFovRad);
        dx = (int)Math.Round(-Math.Tan(clampedYaw * Math.PI / 180.0) * focalPx);
        dy = (int)Math.Round(Math.Tan(clampedPitch * Math.PI / 180.0) * focalPx);
        // keep safe bounds
        dx = Math.Max(-screenW * 2, Math.Min(screenW * 2, dx));
        dy = Math.Max(-screenH * 2, Math.Min(screenH * 2, dy));
    }

    // Standard 48-byte OpenTrack UDP packet: <6d (x, y, z, yaw, pitch, roll)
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
                StatusText = "无法连接 TCP " + _host + ":" + _port + "（请确认 N3 已连接且运行 n3_head_rx）";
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
                            else if (counter == 2) StatusText = "暂未收到姿态数据 (HEAD_NO_DATA)";
                            else if (counter == 3) StatusText = "眼镜拒绝开启姿态流 (HEAD_REFUSED)";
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

public static class N3Gamepad {
    [StructLayout(LayoutKind.Sequential)]
    struct JOYINFOEX {
        public uint dwSize;
        public uint dwFlags;
        public uint dwXpos;
        public uint dwYpos;
        public uint dwZpos;
        public uint dwRpos;
        public uint dwUpos;
        public uint dwVpos;
        public uint dwButtons;
        public uint dwButtonNumber;
        public uint dwPOV;
        public uint dwReserved1;
        public uint dwReserved2;
    }

    [DllImport("winmm.dll")]
    static extern int joyGetNumDevs();

    [DllImport("winmm.dll")]
    static extern int joyGetPosEx(uint uJoyID, ref JOYINFOEX pji);

    public static bool Read(out int joyId, out double axX, out double axY, out uint buttons) {
        joyId = -1; axX = 0; axY = 0; buttons = 0;
        int n = Math.Min(4, joyGetNumDevs());
        JOYINFOEX info = new JOYINFOEX();
        info.dwSize = (uint)Marshal.SizeOf(typeof(JOYINFOEX));
        info.dwFlags = 0xFF; // JOY_RETURNALL
        for (uint id = 0; id < n; id++) {
            if (joyGetPosEx(id, ref info) == 0) {
                joyId = (int)id;
                axX = (info.dwXpos - 32767.5) / 32767.5;
                axY = (info.dwYpos - 32767.5) / 32767.5;
                if (Math.Abs(axX) < 0.08) axX = 0;
                if (Math.Abs(axY) < 0.08) axY = 0;
                buttons = info.dwButtons;
                return true;
            }
        }
        return false;
    }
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

# ---- SelfTest mode (no goggles required) ----
if ($SelfTest) {
    # 1. Quaternion -> Euler
    $e0 = [N3HeadMath]::QuatToEuler(1, 0, 0, 0)
    if ([Math]::Abs($e0.Yaw) -gt 0.01 -or [Math]::Abs($e0.Pitch) -gt 0.01 -or [Math]::Abs($e0.Roll) -gt 0.01) {
        throw "Identity quaternion failed: $($e0.Yaw), $($e0.Pitch), $($e0.Roll)"
    }
    # 90 deg yaw about Z: q = (cos 45, 0, 0, sin 45)
    $s45 = [float][Math]::Sqrt(0.5)
    $e90 = [N3HeadMath]::QuatToEuler($s45, 0, 0, $s45)
    if ([Math]::Abs($e90.Yaw - 90.0) -gt 0.1) { throw "90deg yaw failed: $($e90.Yaw)" }

    # 2. N3HT 32-byte record decode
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
    $okRec = [N3HeadMath]::TryParseRecord($rec, 0, [ref]$kind, [ref]$cnt, [ref]$us, [ref]$qw, [ref]$qx, [ref]$qy, [ref]$qz)
    if (-not $okRec -or $kind -ne 1 -or $cnt -ne 42) { throw "N3HT parse failed" }

    # 3. Projection sign check (turn head right -> screen shifts left; look up -> screen shifts down)
    [int]$dx = 0; [int]$dy = 0
    [N3HeadMath]::ProjectOffset(20.0, 10.0, 70.0, 1920, 1080, [ref]$dx, [ref]$dy)
    if ($dx -ge 0 -or $dy -le 0) { throw "Projection sign wrong: dx=$dx dy=$dy" }

    # 4. OpenTrack UDP loopback packet verify (48 bytes <6d)
    $udpRx = New-Object System.Net.Sockets.UdpClient(0)
    $udpPort = $udpRx.Client.LocalEndPoint.Port
    $udpRx.Client.ReceiveTimeout = 2000
    $udpTx = New-Object System.Net.Sockets.UdpClient
    $pkt = [N3HeadMath]::BuildOpenTrackPacket(15.5, -6.25, 2.0)
    [void]$udpTx.Send($pkt, $pkt.Length, '127.0.0.1', $udpPort)
    $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
    $got = $udpRx.Receive([ref]$ep)
    $udpTx.Close(); $udpRx.Close()
    if ($got.Length -ne 48) { throw "OpenTrack packet size mismatch: $($got.Length)" }
    $rYaw = [BitConverter]::ToDouble($got, 24)
    $rPitch = [BitConverter]::ToDouble($got, 32)
    $rRoll = [BitConverter]::ToDouble($got, 40)
    if ([Math]::Abs($rYaw - 15.5) -gt 0.001 -or [Math]::Abs($rPitch + 6.25) -gt 0.001 -or [Math]::Abs($rRoll - 2.0) -gt 0.001) {
        throw "OpenTrack decode mismatch: $rYaw, $rPitch, $rRoll"
    }

    # 5. Gamepad init check (no crash without controller)
    [int]$jid = -1; [double]$gx = 0; [double]$gy = 0; [uint32]$gb = 0
    $joyFound = [N3Gamepad]::Read([ref]$jid, [ref]$gx, [ref]$gy, [ref]$gb)

    Write-Output "SELFTEST_OK | Euler90=$([Math]::Round($e90.Yaw,1)) | N3HT=OK | Proj=(dx=$dx,dy=$dy) | OpenTrackUDP=48B_OK | GamepadPresent=$joyFound"
    exit 0
}

# ---- Interactive WinForms Widget Hub ----
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:useSim = [bool]$Simulate
$script:headClient = $null
$script:udpClient = New-Object System.Net.Sockets.UdpClient
$script:udpSent = 0

$script:centerYaw = 0.0
$script:centerPitch = 0.0
$script:centerRoll = 0.0
$script:simYaw = 0.0
$script:simPitch = 0.0
$script:simRoll = 0.0
$script:smYaw = 0.0
$script:smPitch = 0.0
$script:smRoll = 0.0
$script:anchorYaw = 0.0
$script:anchorPitch = 0.0
$script:trimYaw = 0.0
$script:trimPitch = 0.0
$script:spatialMode = 'anchor' # anchor | arc | follow
$script:pinnedHwnd = [IntPtr]::Zero
$script:pinnedBaseRect = $null
$script:lastJoyBtn = [uint32]0
$script:dragging = $false
$script:dragStartX = 0
$script:dragStartY = 0
$script:dragYaw0 = 0.0
$script:dragPitch0 = 0.0
$script:autoDemo = $false
$script:demoT = 0.0

$script:headDeployedSerial = ''
$script:adbExe = Join-Path $OpenN3Dir 'bin\adb.exe'
$script:localHeadRx = Join-Path $OpenN3Dir 'bin\n3_head_rx'
$script:remoteHeadDir = '/data/local/tmp/odji'
$script:remoteHeadRx = '/data/local/tmp/odji/n3_head_rx'
$script:expectedHeadSha = '0a8f1ee41c90d907a89104cd344732b89899f0376a4713257ef5e08360bfe445'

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
    } catch {
        return $null
    }
}

function Stop-N3HeadRxGraceful {
    if ($script:headDeployedSerial -and (Test-Path -LiteralPath $script:adbExe)) {
        try {
            [void](Invoke-AdbRaw $script:adbExe @('-s', $script:headDeployedSerial, 'shell', "touch $($script:remoteHeadDir)/head_stop"))
        } catch {}
        $script:headDeployedSerial = ''
    }
}

# Optional helper: auto-deploy n3_head_rx and connect live if not in -Simulate mode
function Try-ConnectLiveHead {
    if ($script:headClient) { $script:headClient.Dispose(); $script:headClient = $null }
    $ser = Ensure-N3HeadRxRunning
    $targetHost = $GogglesHost
    & ping.exe -n 1 -w 350 $GogglesHost >$null 2>&1
    if ($LASTEXITCODE -ne 0) {
        $targetHost = '127.0.0.1'
        if ($ser) {
            [void](Invoke-AdbRaw $script:adbExe @('-s', $ser, 'forward', "tcp:$HeadPort", "tcp:$HeadPort"))
        }
    }
    $script:headClient = New-Object N3HeadClient($targetHost, $HeadPort)
    $script:headClient.Start()
}

# Main dark control hub
$form = New-Object System.Windows.Forms.Form
$form.Text = 'N3 陀螺仪 & 空间小组件中心'
$form.Size = New-Object System.Drawing.Size(780, 560)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.BackColor = [System.Drawing.Color]::FromArgb(14, 17, 23)
$form.ForeColor = [System.Drawing.Color]::FromArgb(235, 238, 242)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false

# Header
$hdrTitle = New-Object System.Windows.Forms.Label
$hdrTitle.Text = 'DJI Goggles N3  ·  陀螺仪与空间锚定小组件'
$hdrTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$hdrTitle.Location = New-Object System.Drawing.Point(20, 14)
$hdrTitle.Size = New-Object System.Drawing.Size(520, 30)

$srcStatus = New-Object System.Windows.Forms.Label
$srcStatus.Text = '模式：模拟预览'
$srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
$srcStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$srcStatus.Location = New-Object System.Drawing.Point(520, 18)
$srcStatus.Size = New-Object System.Drawing.Size(230, 24)

# ---- Widget 1: Artificial Horizon Dial (GDI+) ----
$dial = New-Object System.Windows.Forms.PictureBox
$dial.Location = New-Object System.Drawing.Point(20, 56)
$dial.Size = New-Object System.Drawing.Size(320, 260)
$dial.BackColor = [System.Drawing.Color]::FromArgb(22, 26, 34)
$dial.Cursor = [System.Windows.Forms.Cursors]::SizeAll

$dial.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $w = $dial.Width; $h = $dial.Height
    $cx = $w / 2.0; $cy = $h / 2.0 - 8

    $g.Clear([System.Drawing.Color]::FromArgb(20, 24, 32))

    # Draw circular artificial horizon
    $r = 95
    $clipPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $clipPath.AddEllipse([float]($cx - $r), [float]($cy - $r), [float]($r * 2), [float]($r * 2))
    $state = $g.Save()
    $g.SetClip($clipPath)
    $g.TranslateTransform([float]$cx, [float]$cy)
    $g.RotateTransform([float](-$script:smRoll))
    $pitchPx = [float]($script:smPitch * 2.1)
    $skyBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(35, 86, 145))
    $gndBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(92, 66, 42))
    $g.FillRectangle($skyBrush, -200, -200 + $pitchPx, 400, 200)
    $g.FillRectangle($gndBrush, -200, $pitchPx, 400, 200)
    $hzPen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
    $g.DrawLine($hzPen, -200, $pitchPx, 200, $pitchPx)
    $tickPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(180, 255, 255, 255), 1)
    foreach ($deg in @(-30, -15, 15, 30)) {
        $yy = [float]($pitchPx - $deg * 2.1)
        $g.DrawLine($tickPen, -28, $yy, 28, $yy)
    }
    $g.Restore($state)

    # Outer bezel & crosshair
    $bzPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(72, 82, 98), 2)
    $g.DrawEllipse($bzPen, [float]($cx - $r), [float]($cy - $r), [float]($r * 2), [float]($r * 2))
    $xhPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(245, 180, 50), 2)
    $g.DrawLine($xhPen, [float]($cx - 26), [float]$cy, [float]($cx - 8), [float]$cy)
    $g.DrawLine($xhPen, [float]($cx + 8), [float]$cy, [float]($cx + 26), [float]$cy)
    $g.DrawEllipse($xhPen, [float]($cx - 3), [float]($cy - 3), 6, 6)

    # Yaw compass bar at bottom
    $barY = $h - 32
    $barPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 80, 96), 1)
    $g.DrawLine($barPen, 20, $barY, $w - 20, $barY)
    $yawX = [float]([Math]::Max(26, [Math]::Min($w - 26, $cx + ($script:smYaw / 90.0) * ($w * 0.5 - 26))))
    $yawBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(76, 195, 138))
    $g.FillRectangle($yawBrush, $yawX - 4, $barY - 6, 8, 12)

    $txtBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(225, 230, 238))
    $smallFont = New-Object System.Drawing.Font('Consolas', 9.5, [System.Drawing.FontStyle]::Bold)
    $info = ("YAW {0,6:F1}  PITCH {1,5:F1}  ROLL {2,5:F1}" -f $script:smYaw, $script:smPitch, $script:smRoll)
    $g.DrawString($info, $smallFont, $txtBrush, 16, $h - 22)

    $skyBrush.Dispose(); $gndBrush.Dispose(); $hzPen.Dispose(); $tickPen.Dispose()
    $bzPen.Dispose(); $xhPen.Dispose(); $barPen.Dispose(); $yawBrush.Dispose()
    $txtBrush.Dispose(); $smallFont.Dispose(); $clipPath.Dispose()
})

# Drag directly on dial in Simulator mode
$dial.Add_MouseDown({
    param($s, $e)
    if ($script:useSim -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:dragging = $true
        $script:autoDemo = $false
        $script:dragStartX = $e.X
        $script:dragStartY = $e.Y
        $script:dragYaw0 = $script:simYaw
        $script:dragPitch0 = $script:simPitch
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

# Right column controls
$grpSource = New-Object System.Windows.Forms.GroupBox
$grpSource.Text = '数据源与姿态校准'
$grpSource.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpSource.Location = New-Object System.Drawing.Point(356, 54)
$grpSource.Size = New-Object System.Drawing.Size(394, 108)

$btnLive = New-Object System.Windows.Forms.Button
$btnLive.Text = '连接 N3 陀螺仪 (5573)'
$btnLive.Location = New-Object System.Drawing.Point(14, 28)
$btnLive.Size = New-Object System.Drawing.Size(176, 32)
$btnLive.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnLive.BackColor = [System.Drawing.Color]::FromArgb(35, 92, 72)
$btnLive.ForeColor = [System.Drawing.Color]::White

$btnSim = New-Object System.Windows.Forms.Button
$btnSim.Text = '模拟预览 (可拖拽表盘)'
$btnSim.Location = New-Object System.Drawing.Point(202, 28)
$btnSim.Size = New-Object System.Drawing.Size(176, 32)
$btnSim.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnSim.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnSim.ForeColor = [System.Drawing.Color]::White

$btnCenter = New-Object System.Windows.Forms.Button
$btnCenter.Text = '一键回中 (Ctrl+Alt+Home)'
$btnCenter.Location = New-Object System.Drawing.Point(14, 66)
$btnCenter.Size = New-Object System.Drawing.Size(176, 30)
$btnCenter.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnCenter.BackColor = [System.Drawing.Color]::FromArgb(48, 66, 98)
$btnCenter.ForeColor = [System.Drawing.Color]::White

$btnDemo = New-Object System.Windows.Forms.Button
$btnDemo.Text = '自动转头演示'
$btnDemo.Location = New-Object System.Drawing.Point(202, 66)
$btnDemo.Size = New-Object System.Drawing.Size(176, 30)
$btnDemo.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnDemo.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnDemo.ForeColor = [System.Drawing.Color]::White

$grpSource.Controls.AddRange(@($btnLive, $btnSim, $btnCenter, $btnDemo))

# ---- Widget 2: Spatial Screen Anchor ----
$grpSpatial = New-Object System.Windows.Forms.GroupBox
$grpSpatial.Text = '空间画面定位 / 3 屏环绕工作台'
$grpSpatial.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpSpatial.Location = New-Object System.Drawing.Point(356, 170)
$grpSpatial.Size = New-Object System.Drawing.Size(394, 146)

$btnAnchor = New-Object System.Windows.Forms.Button
$btnAnchor.Text = '开启空间画布窗口'
$btnAnchor.Location = New-Object System.Drawing.Point(14, 28)
$btnAnchor.Size = New-Object System.Drawing.Size(176, 32)
$btnAnchor.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnAnchor.BackColor = [System.Drawing.Color]::FromArgb(52, 108, 172)
$btnAnchor.ForeColor = [System.Drawing.Color]::White

$btnPinHere = New-Object System.Windows.Forms.Button
$btnPinHere.Text = '定格到当前视线 (Ctrl+Alt+P)'
$btnPinHere.Location = New-Object System.Drawing.Point(202, 28)
$btnPinHere.Size = New-Object System.Drawing.Size(176, 32)
$btnPinHere.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnPinHere.BackColor = [System.Drawing.Color]::FromArgb(72, 60, 128)
$btnPinHere.ForeColor = [System.Drawing.Color]::White

$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbMode.Location = New-Object System.Drawing.Point(14, 70)
$cmbMode.Size = New-Object System.Drawing.Size(176, 26)
[void]$cmbMode.Items.Add('空间锚定 (固定在空中)')
[void]$cmbMode.Items.Add('3 屏环绕 (左右转头切屏)')
[void]$cmbMode.Items.Add('自由随动 (轻微防抖)')
$cmbMode.SelectedIndex = 0

$lblFov = New-Object System.Windows.Forms.Label
$lblFov.Text = 'FOV: 70°  平滑: 0.35'
$lblFov.Location = New-Object System.Drawing.Point(202, 74)
$lblFov.Size = New-Object System.Drawing.Size(176, 20)

$cmbWin = New-Object System.Windows.Forms.ComboBox
$cmbWin.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbWin.Location = New-Object System.Drawing.Point(14, 106)
$cmbWin.Size = New-Object System.Drawing.Size(262, 26)

$btnPinWin = New-Object System.Windows.Forms.Button
$btnPinWin.Text = '绑定/解除'
$btnPinWin.Location = New-Object System.Drawing.Point(284, 104)
$btnPinWin.Size = New-Object System.Drawing.Size(94, 28)
$btnPinWin.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnPinWin.BackColor = [System.Drawing.Color]::FromArgb(44, 52, 66)
$btnPinWin.ForeColor = [System.Drawing.Color]::White

$grpSpatial.Controls.AddRange(@($btnAnchor, $btnPinHere, $cmbMode, $lblFov, $cmbWin, $btnPinWin))

# ---- Widget 3: OpenTrack UDP Bridge ----
$grpOt = New-Object System.Windows.Forms.GroupBox
$grpOt.Text = 'OpenTrack 游戏头追转发 (UDP 4242)'
$grpOt.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpOt.Location = New-Object System.Drawing.Point(20, 326)
$grpOt.Size = New-Object System.Drawing.Size(320, 114)

$chkOt = New-Object System.Windows.Forms.CheckBox
$chkOt.Text = "启用 UDP 转发 ($OpenTrackHost`:$OpenTrackPort)"
$chkOt.Location = New-Object System.Drawing.Point(14, 28)
$chkOt.Size = New-Object System.Drawing.Size(290, 24)
$chkOt.Checked = $false

$chkFlipYaw = New-Object System.Windows.Forms.CheckBox
$chkFlipYaw.Text = '反转 Yaw'
$chkFlipYaw.Location = New-Object System.Drawing.Point(14, 58)
$chkFlipYaw.Size = New-Object System.Drawing.Size(90, 22)

$chkFlipPitch = New-Object System.Windows.Forms.CheckBox
$chkFlipPitch.Text = '反转 Pitch'
$chkFlipPitch.Location = New-Object System.Drawing.Point(110, 58)
$chkFlipPitch.Size = New-Object System.Drawing.Size(96, 22)

$chkFlipRoll = New-Object System.Windows.Forms.CheckBox
$chkFlipRoll.Text = '反转 Roll'
$chkFlipRoll.Location = New-Object System.Drawing.Point(214, 58)
$chkFlipRoll.Size = New-Object System.Drawing.Size(90, 22)

$lblOtStat = New-Object System.Windows.Forms.Label
$lblOtStat.Text = '已发送 UDP 包: 0'
$lblOtStat.ForeColor = [System.Drawing.Color]::FromArgb(145, 155, 170)
$lblOtStat.Location = New-Object System.Drawing.Point(14, 84)
$lblOtStat.Size = New-Object System.Drawing.Size(290, 20)

$grpOt.Controls.AddRange(@($chkOt, $chkFlipYaw, $chkFlipPitch, $chkFlipRoll, $lblOtStat))

# ---- Widget 4: Flight Controller / Gamepad Pairing ----
$grpPad = New-Object System.Windows.Forms.GroupBox
$grpPad.Text = '飞行手柄 / 游戏手柄联动 (WinMM / ViGEm)'
$grpPad.ForeColor = [System.Drawing.Color]::FromArgb(180, 190, 205)
$grpPad.Location = New-Object System.Drawing.Point(356, 326)
$grpPad.Size = New-Object System.Drawing.Size(394, 114)

$lblPad = New-Object System.Windows.Forms.Label
$lblPad.Text = '未检测到手柄（支持 Xbox 及 DJI-RC-Emulator 映射后的 RC-N3 / Motion 3）'
$lblPad.ForeColor = [System.Drawing.Color]::FromArgb(170, 180, 195)
$lblPad.Location = New-Object System.Drawing.Point(14, 26)
$lblPad.Size = New-Object System.Drawing.Size(366, 36)

$lblPadMap = New-Object System.Windows.Forms.Label
$lblPadMap.Text = '按键 1 (A/扳机): 回中   |   按键 2 (B): 定格到当前视线`n按键 3 (X): 切换模式     |   摇杆 X/Y: 微调空间画面位置' -replace '`n', "`n"
$lblPadMap.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
$lblPadMap.Location = New-Object System.Drawing.Point(14, 64)
$lblPadMap.Size = New-Object System.Drawing.Size(366, 40)

$grpPad.Controls.AddRange(@($lblPad, $lblPadMap))

# Footer note
$footer = New-Object System.Windows.Forms.Label
$footer.Text = "提示：如在 01.00.0900 上使用实时陀螺仪，请先运行 scripts\Get-N3-HeadRx.ps1 下载 n3_head_rx；`n在无眼镜连接或测试阶段，可直接拖拽左上角地平仪或点「自动转头演示」体验空间锚定效果。"
$footer.ForeColor = [System.Drawing.Color]::FromArgb(135, 145, 160)
$footer.Location = New-Object System.Drawing.Point(20, 456)
$footer.Size = New-Object System.Drawing.Size(730, 46)

$form.Controls.AddRange(@($hdrTitle, $srcStatus, $dial, $grpSource, $grpSpatial, $grpOt, $grpPad, $footer))

# ---- Spatial 3-Panel Arc Canvas Window ----
$canvas = New-Object System.Windows.Forms.Form
$canvas.Text = 'N3 空间画布 (3 屏环绕 / 空间锚定预览)'
$canvas.BackColor = [System.Drawing.Color]::FromArgb(8, 10, 14)
$canvas.Size = New-Object System.Drawing.Size(1280, 720)
$canvas.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$canvas.TopMost = $true

$cardLeft = New-Object System.Windows.Forms.Label
$cardLeft.Text = "左侧空间窗 (-35°)`n`n姿态遥测 / 仪表`nYaw: 0°  Pitch: 0°"
$cardLeft.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$cardLeft.ForeColor = [System.Drawing.Color]::White
$cardLeft.BackColor = [System.Drawing.Color]::FromArgb(24, 38, 58)
$cardLeft.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardLeft.Size = New-Object System.Drawing.Size(340, 260)

$cardCenter = New-Object System.Windows.Forms.Label
$cardCenter.Text = "正前方主空间屏 (0°)`n`n空间锚定画面位置`n转头试试看，我会稳稳停在空间里！"
$cardCenter.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 16, [System.Drawing.FontStyle]::Bold)
$cardCenter.ForeColor = [System.Drawing.Color]::White
$cardCenter.BackColor = [System.Drawing.Color]::FromArgb(26, 62, 52)
$cardCenter.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardCenter.Size = New-Object System.Drawing.Size(480, 300)

$cardRight = New-Object System.Windows.Forms.Label
$cardRight.Text = "右侧空间窗 (+35°)`n`n手柄与系统状态`n时间: --:--:--"
$cardRight.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$cardRight.ForeColor = [System.Drawing.Color]::White
$cardRight.BackColor = [System.Drawing.Color]::FromArgb(56, 36, 68)
$cardRight.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$cardRight.Size = New-Object System.Drawing.Size(340, 260)

$canvas.Controls.AddRange(@($cardLeft, $cardCenter, $cardRight))
$canvas.Add_FormClosing({
    param($s, $e)
    if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
        $e.Cancel = $true
        $canvas.Hide()
    }
})

# Populate window list for pinning real Windows apps
$script:winHandles = @()
function Refresh-WinList {
    $cmbWin.Items.Clear()
    [void]$cmbWin.Items.Add('（不绑定真实窗口，仅驱动空间画布）')
    $script:winHandles = @([IntPtr]::Zero)
    $wins = [N3Win32]::ListVisibleWindows()
    foreach ($kv in $wins) {
        if ($kv.Value -eq $form.Text -or $kv.Value -eq $canvas.Text) { continue }
        [void]$cmbWin.Items.Add($kv.Value)
        $script:winHandles += $kv.Key
    }
    $cmbWin.SelectedIndex = 0
}
Refresh-WinList

# Actions
$doCenter = {
    if ($script:useSim) {
        $script:simYaw = 0.0; $script:simPitch = 0.0; $script:simRoll = 0.0
    } elseif ($script:headClient) {
        $script:centerYaw = $script:headClient.RawYaw
        $script:centerPitch = $script:headClient.RawPitch
        $script:centerRoll = $script:headClient.RawRoll
    }
    $script:anchorYaw = 0.0
    $script:anchorPitch = 0.0
    $script:trimYaw = 0.0
    $script:trimPitch = 0.0
}

$doAnchorHere = {
    $script:anchorYaw = $script:smYaw
    $script:anchorPitch = $script:smPitch
}

$btnLive.Add_Click({
    $script:useSim = $false
    $script:autoDemo = $false
    Try-ConnectLiveHead
})
$btnSim.Add_Click({
    $script:useSim = $true
    if ($script:headClient) { $script:headClient.Dispose(); $script:headClient = $null }
    Stop-N3HeadRxGraceful
})
$btnCenter.Add_Click($doCenter)
$btnDemo.Add_Click({
    $script:useSim = $true
    $script:autoDemo = -not $script:autoDemo
    $btnDemo.Text = if ($script:autoDemo) { '停止转头演示' } else { '自动转头演示' }
})
$btnPinHere.Add_Click($doAnchorHere)
$btnAnchor.Add_Click({
    if ($canvas.Visible) {
        $canvas.Hide()
        $btnAnchor.Text = '开启空间画布窗口'
    } else {
        # Prefer secondary virtual screen if present
        $sec = [System.Windows.Forms.Screen]::AllScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
        if ($sec) {
            $canvas.Bounds = $sec.Bounds
        }
        $canvas.Show()
        $btnAnchor.Text = '关闭空间画布窗口'
    }
})
$cmbMode.Add_SelectedIndexChanged({
    switch ($cmbMode.SelectedIndex) {
        0 { $script:spatialMode = 'anchor' }
        1 { $script:spatialMode = 'arc' }
        2 { $script:spatialMode = 'follow' }
    }
})
$btnPinWin.Add_Click({
    if ($script:pinnedHwnd -ne [IntPtr]::Zero) {
        $script:pinnedHwnd = [IntPtr]::Zero
        $script:pinnedBaseRect = $null
        $btnPinWin.Text = '绑定/解除'
        return
    }
    $idx = $cmbWin.SelectedIndex
    if ($idx -gt 0 -and $idx -lt $script:winHandles.Count) {
        $h = $script:winHandles[$idx]
        $rect = New-Object N3Win32+RECT
        if ([N3Win32]::GetWindowRect($h, [ref]$rect)) {
            $script:pinnedHwnd = $h
            $script:pinnedBaseRect = $rect
            $btnPinWin.Text = '已绑定(点解)'
        }
    }
})

if (-not $script:useSim) {
    Try-ConnectLiveHead
}

# 33 ms (~30 Hz UI update) timer
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 33
$script:prevHotCenter = $false
$script:prevHotPin = $false

$timer.Add_Tick({
    # 1. Global hotkeys: Ctrl+Alt+Home (center), Ctrl+Alt+P (anchor here)
    $ctrl = ([N3Win32]::GetAsyncKeyState(0x11) -band 0x8000) -ne 0
    $alt = ([N3Win32]::GetAsyncKeyState(0x12) -band 0x8000) -ne 0
    $homeKey = ([N3Win32]::GetAsyncKeyState(0x24) -band 0x8000) -ne 0
    $pKey = ([N3Win32]::GetAsyncKeyState(0x50) -band 0x8000) -ne 0
    if ($ctrl -and $alt -and $homeKey -and -not $script:prevHotCenter) { & $doCenter }
    if ($ctrl -and $alt -and $pKey -and -not $script:prevHotPin) { & $doAnchorHere }
    $script:prevHotCenter = ($ctrl -and $alt -and $homeKey)
    $script:prevHotPin = ($ctrl -and $alt -and $pKey)

    # 2. Poll Gamepad / DJI RC Emulator
    [int]$jid = -1; [double]$gx = 0; [double]$gy = 0; [uint32]$gb = 0
    if ([N3Gamepad]::Read([ref]$jid, [ref]$gx, [ref]$gy, [ref]$gb)) {
        $edges = $gb -band (-bnot $script:lastJoyBtn)
        if ($edges -band 1) { & $doCenter }
        if ($edges -band 2) { & $doAnchorHere }
        if ($edges -band 4) { $cmbMode.SelectedIndex = ($cmbMode.SelectedIndex + 1) % 3 }
        if ($edges -band 8) { $btnAnchor.PerformClick() }
        $script:lastJoyBtn = $gb
        if ($gx -ne 0 -or $gy -ne 0) {
            $script:trimYaw = [Math]::Max(-60, [Math]::Min(60, $script:trimYaw + $gx * 1.2))
            $script:trimPitch = [Math]::Max(-40, [Math]::Min(40, $script:trimPitch - $gy * 1.0))
        }
        $lblPad.Text = ("手柄 #{0} 已连接  |  摇杆: ({1:+0.00;-0.00}, {2:+0.00;-0.00})  |  按键位: 0x{3:X}" -f $jid, $gx, $gy, $gb)
        $lblPad.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
    } else {
        $lblPad.Text = '未检测到手柄（支持 Xbox 及 DJI-RC-Emulator 映射后的 RC-N3 / Motion 3）'
        $lblPad.ForeColor = [System.Drawing.Color]::FromArgb(165, 175, 190)
    }

    # 3. Sample head pose
    $rawY = 0.0; $rawP = 0.0; $rawR = 0.0
    if ($script:useSim) {
        if ($script:autoDemo) {
            $script:demoT += 0.045
            $script:simYaw = [Math]::Sin($script:demoT) * 32.0
            $script:simPitch = [Math]::Sin($script:demoT * 0.7) * 14.0
            $script:simRoll = [Math]::Sin($script:demoT * 0.5) * 8.0
        }
        $rawY = $script:simYaw; $rawP = $script:simPitch; $rawR = $script:simRoll
        $srcStatus.Text = '模式：模拟预览'
        $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(240, 182, 74)
    } elseif ($script:headClient) {
        $rawY = [N3HeadMath]::Wrap180($script:headClient.RawYaw - $script:centerYaw)
        $rawP = [N3HeadMath]::Wrap180($script:headClient.RawPitch - $script:centerPitch)
        $rawR = [N3HeadMath]::Wrap180($script:headClient.RawRoll - $script:centerRoll)
        if ($script:headClient.Connected) {
            $srcStatus.Text = ("N3 实时: {0:F0} Hz" -f $script:headClient.Hz)
            $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 195, 138)
        } else {
            $srcStatus.Text = $script:headClient.StatusText
            $srcStatus.ForeColor = [System.Drawing.Color]::FromArgb(245, 158, 11)
        }
    }

    if ($chkFlipYaw.Checked) { $rawY = -$rawY }
    if ($chkFlipPitch.Checked) { $rawP = -$rawP }
    if ($chkFlipRoll.Checked) { $rawR = -$rawR }

    # 4. Smoothing + deadzone
    $alpha = 0.35
    $script:smYaw = $script:smYaw + $alpha * ([N3HeadMath]::ApplyDeadzone($rawY, 0.25) - $script:smYaw)
    $script:smPitch = $script:smPitch + $alpha * ([N3HeadMath]::ApplyDeadzone($rawP, 0.25) - $script:smPitch)
    $script:smRoll = $script:smRoll + $alpha * ([N3HeadMath]::ApplyDeadzone($rawR, 0.25) - $script:smRoll)

    $dial.Invalidate()

    # 5. OpenTrack UDP output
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

    # 6. Project spatial canvas & optional real window
    $dYaw = if ($script:spatialMode -eq 'follow') { $script:smYaw * 0.12 - $script:trimYaw } else { ($script:smYaw - $script:anchorYaw) - $script:trimYaw }
    $dPitch = if ($script:spatialMode -eq 'follow') { $script:smPitch * 0.12 - $script:trimPitch } else { ($script:smPitch - $script:anchorPitch) - $script:trimPitch }

    if ($canvas.Visible) {
        $cw = $canvas.ClientSize.Width; $ch = $canvas.ClientSize.Height
        [int]$dx = 0; [int]$dy = 0
        [N3HeadMath]::ProjectOffset($dYaw, $dPitch, 70.0, $cw, $ch, [ref]$dx, [ref]$dy)
        $cardCenter.Location = New-Object System.Drawing.Point([int](($cw - $cardCenter.Width) / 2 + $dx), [int](($ch - $cardCenter.Height) / 2 + $dy))
        $cardCenter.Text = ("正前方主空间屏 (0°)`n`n模式: {0}`n偏移: X={1} px  Y={2} px`n微调: ({3:F0}°, {4:F0}°)" -f $script:spatialMode, $dx, $dy, $script:trimYaw, $script:trimPitch)
        if ($script:spatialMode -eq 'arc') {
            [int]$lx = 0; [int]$ly = 0; [int]$rx = 0; [int]$ry = 0
            [N3HeadMath]::ProjectOffset($dYaw + 35.0, $dPitch, 70.0, $cw, $ch, [ref]$lx, [ref]$ly)
            [N3HeadMath]::ProjectOffset($dYaw - 35.0, $dPitch, 70.0, $cw, $ch, [ref]$rx, [ref]$ry)
            $cardLeft.Visible = $true; $cardRight.Visible = $true
            $cardLeft.Location = New-Object System.Drawing.Point([int](($cw - $cardLeft.Width) / 2 + $lx), [int](($ch - $cardLeft.Height) / 2 + $ly))
            $cardRight.Location = New-Object System.Drawing.Point([int](($cw - $cardRight.Width) / 2 + $rx), [int](($ch - $cardRight.Height) / 2 + $ry))
            $cardLeft.Text = ("左侧空间窗 (-35°)`n`nYaw: {0:F1}°`nPitch: {1:F1}°`nRoll: {2:F1}°" -f $script:smYaw, $script:smPitch, $script:smRoll)
            $cardRight.Text = ("右侧空间窗 (+35°)`n`n时间: {0}`nOpenTrack 包: {1}" -f (Get-Date -Format 'HH:mm:ss'), $script:udpSent)
        } else {
            $cardLeft.Visible = $false; $cardRight.Visible = $false
        }
    }

    if ($script:pinnedHwnd -ne [IntPtr]::Zero -and $script:pinnedBaseRect) {
        [int]$wx = 0; [int]$wy = 0
        $w = $script:pinnedBaseRect.Right - $script:pinnedBaseRect.Left
        $h = $script:pinnedBaseRect.Bottom - $script:pinnedBaseRect.Top
        [N3HeadMath]::ProjectOffset($dYaw, $dPitch, 70.0, 1920, 1080, [ref]$wx, [ref]$wy)
        # SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOSIZE = 0x0015
        [void][N3Win32]::SetWindowPos($script:pinnedHwnd, [IntPtr]::Zero, $script:pinnedBaseRect.Left + $wx, $script:pinnedBaseRect.Top + $wy, $w, $h, 0x0015)
    }
})
$timer.Start()

$form.Add_FormClosed({
    $timer.Stop()
    if ($script:headClient) { $script:headClient.Dispose() }
    Stop-N3HeadRxGraceful
    if ($script:udpClient) { $script:udpClient.Close() }
    $canvas.Dispose()
})

[System.Windows.Forms.Application]::Run($form)
