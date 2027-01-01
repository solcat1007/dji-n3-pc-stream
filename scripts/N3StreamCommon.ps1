# Shared multi-GPU streaming engine for DJI Goggles N3 (VIDEO0 zero-copy).
# Supports NVIDIA (dxgi-nvenc / d3d11-nvenc), Intel (qsv-zc), AMD (amf-d3d11), and CPU (cpu-x264).
# Latency presets: ultra | balanced | quality

$script:N3CommonTypesLoaded = $false

function Initialize-N3Types {
    if ($script:N3CommonTypesLoaded) { return }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    if (-not ('N3DisplayHelper' -as [type])) {
        $csDisplay = @'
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
        Add-Type -TypeDefinition $csDisplay
    }

    if (-not ('N3FfmpegStreamer' -as [type])) {
        $csStream = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Threading;

public sealed class N3FfmpegStreamer : IDisposable {
    static readonly byte[] AUD = new byte[] { 0x00, 0x00, 0x00, 0x01, 0x09 };
    const int MAX_PENDING_BYTES = 4 * 1024 * 1024;
    const int READ_CHUNK_BYTES = 16384; // smaller chunk for lower frame-dispatch latency

    readonly string _ffmpegExe;
    readonly string _arguments;
    readonly string _host;
    readonly int _port;

    volatile bool _stopRequested;
    volatile bool _isRunning;
    volatile int _exitCode;
    volatile string _lastError = "";
    long _frames;
    long _bytes;
    double _currentFps;
    double _currentMbps;
    double _lastSendMs;
    readonly object _statLock = new object();

    Process _proc;
    TcpClient _client;
    Thread _worker;
    Thread _stderrThread;
    readonly object _errLock = new object();
    readonly List<string> _errLines = new List<string>();

    public bool IsRunning { get { return _isRunning; } }
    public int ExitCode { get { return _exitCode; } }
    public string LastError { get { return _lastError; } }
    public long Frames { get { return Interlocked.Read(ref _frames); } }
    public double CurrentFps { get { lock (_statLock) return _currentFps; } }
    public double CurrentMbps { get { lock (_statLock) return _currentMbps; } }
    public double LastSendMs { get { lock (_statLock) return _lastSendMs; } }

    public N3FfmpegStreamer(string ffmpegExe, string arguments, string host, int port) {
        _ffmpegExe = ffmpegExe;
        _arguments = arguments;
        _host = host;
        _port = port;
    }

    static int FindAud(byte[] buf, int len, int start) {
        int limit = len - 5;
        for (int i = start; i <= limit; i++) {
            if (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 0 && buf[i + 3] == 1 && buf[i + 4] == 9) {
                return i;
            }
        }
        return -1;
    }

    static double WriteFrame(NetworkStream ns, byte[] buf, int offset, int count, Stopwatch sendSw, byte[] pktBuf) {
        sendSw.Restart();
        int total = count + 4;
        if (total <= pktBuf.Length) {
            pktBuf[0] = (byte)(count & 0xFF);
            pktBuf[1] = (byte)((count >> 8) & 0xFF);
            pktBuf[2] = (byte)((count >> 16) & 0xFF);
            pktBuf[3] = (byte)((count >> 24) & 0xFF);
            Buffer.BlockCopy(buf, offset, pktBuf, 4, count);
            ns.Write(pktBuf, 0, total); // single syscall per AU cuts latency vs 2 writes
        } else {
            byte[] hdr = new byte[4];
            hdr[0] = (byte)(count & 0xFF);
            hdr[1] = (byte)((count >> 8) & 0xFF);
            hdr[2] = (byte)((count >> 16) & 0xFF);
            hdr[3] = (byte)((count >> 24) & 0xFF);
            ns.Write(hdr, 0, 4);
            ns.Write(buf, offset, count);
        }
        sendSw.Stop();
        return sendSw.Elapsed.TotalMilliseconds;
    }

    string GetTailErrors() {
        lock (_errLock) {
            return string.Join(" | ", _errLines.ToArray());
        }
    }

    public int Run(int durationSec, bool printStats) {
        _stopRequested = false;
        _isRunning = true;
        _exitCode = 0;
        _lastError = "";
        Interlocked.Exchange(ref _frames, 0);
        Interlocked.Exchange(ref _bytes, 0);

        NetworkStream ns = null;
        try {
            _client = new TcpClient();
            _client.NoDelay = true;
            _client.SendTimeout = 5000;
            _client.SendBufferSize = 65536; // cap kernel send queue to avoid stale-frame buildup
            IAsyncResult ar = _client.BeginConnect(_host, _port, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(6000) || !_client.Connected) {
                throw new IOException("Timed out connecting to " + _host + ":" + _port);
            }
            _client.EndConnect(ar);
            ns = _client.GetStream();

            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = _ffmpegExe;
            psi.Arguments = _arguments;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;

            _proc = Process.Start(psi);
            if (_proc == null) throw new IOException("Failed to start ffmpeg.exe");

            _stderrThread = new Thread(delegate() {
                try {
                    string line;
                    while ((line = _proc.StandardError.ReadLine()) != null) {
                        string t = line.Trim();
                        if (t.Length > 0) {
                            lock (_errLock) {
                                _errLines.Add(t);
                                if (_errLines.Count > 24) _errLines.RemoveAt(0);
                            }
                        }
                    }
                } catch { }
            });
            _stderrThread.IsBackground = true;
            _stderrThread.Start();

            Stream stdout = _proc.StandardOutput.BaseStream;
            byte[] readBuf = new byte[READ_CHUNK_BYTES];
            byte[] pktBuf = new byte[256 * 1024];
            byte[] pending = new byte[256 * 1024];
            int pendingLen = 0;

            Stopwatch sw = Stopwatch.StartNew();
            Stopwatch sendSw = new Stopwatch();
            double winStart = sw.Elapsed.TotalSeconds;
            long winFrames = 0;
            long winBytes = 0;
            double lastSendMs = 0;

            while (!_stopRequested) {
                if (durationSec > 0 && sw.Elapsed.TotalSeconds >= durationSec) {
                    break;
                }
                int n = stdout.Read(readBuf, 0, readBuf.Length);
                if (n <= 0) {
                    if (!_stopRequested && pendingLen > 5) {
                        int fp = FindAud(pending, pendingLen, 0);
                        if (fp >= 0 && pendingLen > fp + 5) {
                            int auLen = pendingLen - fp;
                            lastSendMs = WriteFrame(ns, pending, fp, auLen, sendSw, pktBuf);
                            Interlocked.Increment(ref _frames);
                            Interlocked.Add(ref _bytes, auLen);
                        }
                    }
                    break;
                }

                if (pendingLen + n > pending.Length) {
                    int newSize = Math.Max(pending.Length * 2, pendingLen + n);
                    byte[] grown = new byte[newSize];
                    Buffer.BlockCopy(pending, 0, grown, 0, pendingLen);
                    pending = grown;
                }
                Buffer.BlockCopy(readBuf, 0, pending, pendingLen, n);
                pendingLen += n;

                int p0 = FindAud(pending, pendingLen, 0);
                if (p0 < 0) {
                    if (pendingLen > 4) {
                        Buffer.BlockCopy(pending, pendingLen - 4, pending, 0, 4);
                        pendingLen = 4;
                    }
                    continue;
                }

                while (true) {
                    int p1 = FindAud(pending, pendingLen, p0 + 5);
                    if (p1 < 0) break;
                    int auLen = p1 - p0;
                    lastSendMs = WriteFrame(ns, pending, p0, auLen, sendSw, pktBuf);
                    Interlocked.Increment(ref _frames);
                    Interlocked.Add(ref _bytes, auLen);
                    winFrames++;
                    winBytes += auLen;
                    p0 = p1;
                }

                if (p0 > 0) {
                    int rem = pendingLen - p0;
                    Buffer.BlockCopy(pending, p0, pending, 0, rem);
                    pendingLen = rem;
                }
                if (pendingLen > MAX_PENDING_BYTES) {
                    Buffer.BlockCopy(pending, pendingLen - 4, pending, 0, 4);
                    pendingLen = 4;
                }

                double now = sw.Elapsed.TotalSeconds;
                if (now - winStart >= 0.5) {
                    double dt = now - winStart;
                    double fps = winFrames / dt;
                    double mbps = (winBytes * 8.0) / (dt * 1000000.0);
                    lock (_statLock) {
                        _currentFps = fps;
                        _currentMbps = mbps;
                        _lastSendMs = lastSendMs;
                    }
                    if (printStats) {
                        Console.WriteLine(string.Format("STATS frames={0} fps={1:F1} mbps={2:F2} send_ms={3:F2}", Interlocked.Read(ref _frames), fps, mbps, lastSendMs));
                    }
                    winStart = now;
                    winFrames = 0;
                    winBytes = 0;
                }
            }

            long finalFrames = Interlocked.Read(ref _frames);
            long finalBytes = Interlocked.Read(ref _bytes);
            if (printStats) {
                double total = Math.Max(0.001, sw.Elapsed.TotalSeconds);
                double avgFps = finalFrames / total;
                double avgMbps = (finalBytes * 8.0) / (total * 1000000.0);
                Console.WriteLine(string.Format("STATS_DONE frames={0} fps={1:F1} mbps={2:F2} send_ms={3:F2} elapsed={4:F2}s", finalFrames, avgFps, avgMbps, lastSendMs, total));
            }

            if (!_stopRequested && finalFrames == 0) {
                string err = GetTailErrors();
                if (string.IsNullOrEmpty(err)) err = "FFmpeg exited without producing frames";
                _lastError = err;
                _exitCode = 2;
                return 2;
            }
            return 0;
        } catch (Exception ex) {
            if (!_stopRequested) {
                string err = GetTailErrors();
                _lastError = string.IsNullOrEmpty(err) ? ex.Message : (ex.Message + " | " + err);
                _exitCode = 1;
                return 1;
            }
            return 0;
        } finally {
            Cleanup();
            _isRunning = false;
        }
    }

    public void StartBackground() {
        _isRunning = true;
        _worker = new Thread(delegate() {
            Run(0, false);
        });
        _worker.IsBackground = true;
        _worker.Start();
    }

    public void Stop() {
        _stopRequested = true;
        Cleanup();
        if (_worker != null && _worker.IsAlive) {
            _worker.Join(2500);
        }
        _isRunning = false;
    }

    void Cleanup() {
        try {
            if (_proc != null) {
                if (!_proc.HasExited) {
                    _proc.Kill();
                    _proc.WaitForExit(1500);
                }
            }
        } catch { }
        try {
            if (_client != null) {
                _client.Close();
            }
        } catch { }
        try {
            if (_stderrThread != null && _stderrThread.IsAlive) {
                _stderrThread.Join(500);
            }
        } catch { }
    }

    public void Dispose() {
        Stop();
        try { if (_proc != null) _proc.Dispose(); } catch { }
    }
}
'@
        Add-Type -TypeDefinition $csStream
    }

    $script:N3CommonTypesLoaded = $true
}

function Get-N3LatencyProfile {
    param(
        [ValidateSet('ultra', 'balanced', 'quality')]
        [string]$LatencyMode = 'balanced'
    )
    switch ($LatencyMode) {
        'ultra' {
            return [PSCustomObject]@{
                Mode          = 'ultra'
                MaxQueued     = 2     # minimum FIFO queue allowed by n3_video0_rx (saves ~16.7ms vs 3)
                NFrames       = 6     # tight VC8000D frame pool
                VbvDivisor    = 8     # ~125ms VBV cap for smooth low-latency CBR
                IdrRefreshSec = 0     # rely on back-channel IDR (no 30s keyframe spikes)
                ForceNoHud    = $true # avoid plane 6 OSD contention
            }
        }
        'balanced' {
            return [PSCustomObject]@{
                Mode          = 'balanced'
                MaxQueued     = 2
                NFrames       = 6
                VbvDivisor    = 6     # ~167ms VBV cap (3x tighter than 500ms)
                IdrRefreshSec = 0
                ForceNoHud    = $false
            }
        }
        'quality' {
            return [PSCustomObject]@{
                Mode          = 'quality'
                MaxQueued     = 3
                NFrames       = 8
                VbvDivisor    = 4     # ~250ms VBV cap for richer motion detail
                IdrRefreshSec = 30
                ForceNoHud    = $false
            }
        }
    }
}

function Invoke-AdbRaw([string]$AdbExe, [string[]]$AdbArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $AdbExe @AdbArgs 2>&1 | ForEach-Object { "$_" }
        $ec = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [PSCustomObject]@{
        ExitCode = $ec
        Output   = ($out -join "`n").Trim()
    }
}

function Test-N3SingleEncoder([string]$Mode, [string]$NativeExe, [string]$FfmpegExe) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Mode -eq 'dxgi-nvenc') {
            if (-not (Test-Path -LiteralPath $NativeExe)) {
                return [PSCustomObject]@{ Mode = $Mode; Ok = $false; Detail = 'native helper not found' }
            }
            $out = & $NativeExe '--probe' 2>&1 | ForEach-Object { "$_" }
            $ec = $LASTEXITCODE
            $detail = if ($ec -eq 0) { 'OK' } else { ($out | Select-Object -Last 1) }
            return [PSCustomObject]@{ Mode = $Mode; Ok = ($ec -eq 0); Detail = "$detail" }
        }

        if (-not (Test-Path -LiteralPath $FfmpegExe)) {
            return [PSCustomObject]@{ Mode = $Mode; Ok = $false; Detail = 'ffmpeg.exe not found' }
        }

        $codecArgs = switch ($Mode) {
            'd3d11-nvenc' { @('-c:v', 'h264_nvenc', '-preset', 'p1', '-tune', 'ull', '-zerolatency', '1') }
            'qsv-zc'      { @('-c:v', 'h264_qsv', '-preset', 'veryfast', '-async_depth', '1') }
            'amf-d3d11'   { @('-c:v', 'h264_amf', '-usage', 'ultralowlatency', '-quality', 'speed') }
            'cpu-x264'    { @('-c:v', 'libx264', '-preset', 'ultrafast', '-tune', 'zerolatency') }
            default       { throw "Unsupported encoder mode: $Mode" }
        }

        $probeArgs = @(
            '-hide_banner', '-loglevel', 'error', '-nostdin',
            '-f', 'lavfi', '-i', 'color=c=black:s=256x256:r=60:d=0.05',
            '-frames:v', '1', '-pix_fmt', 'nv12'
        ) + $codecArgs + @('-f', 'null', '-')

        $out = & $FfmpegExe @probeArgs 2>&1 | ForEach-Object { "$_" }
        $ec = $LASTEXITCODE
        $detail = if ($ec -eq 0) { 'OK' } else { (($out | Select-Object -Last 1) -replace '\s+', ' ').Trim() }
        if (-not $detail) { $detail = "rc=$ec" }
        return [PSCustomObject]@{ Mode = $Mode; Ok = ($ec -eq 0); Detail = "$detail" }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Test-N3Encoders {
    param(
        [string]$NativeExe,
        [string]$FfmpegExe,
        [string]$Only = '',
        [switch]$First
    )
    $order = @('dxgi-nvenc', 'd3d11-nvenc', 'qsv-zc', 'amf-d3d11', 'cpu-x264')
    $available = New-Object System.Collections.Generic.List[string]
    $details = [ordered]@{}

    foreach ($mode in $order) {
        if ($Only -and $mode -ne $Only) { continue }
        $r = Test-N3SingleEncoder -Mode $mode -NativeExe $NativeExe -FfmpegExe $FfmpegExe
        $details[$mode] = $r.Detail
        if ($r.Ok) {
            $available.Add($mode)
            if ($First) { break }
        }
    }

    $selected = if ($available.Count -gt 0) { $available[0] } else { '' }
    return [PSCustomObject]@{
        Selected  = $selected
        Available = $available.ToArray()
        Details   = $details
    }
}

function Build-N3FfmpegArgs {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('d3d11-nvenc', 'qsv-zc', 'amf-d3d11', 'cpu-x264')][string]$Mode,
        [int]$OutputIdx = 0,
        [uint32]$AdapterVendorId = 0,
        [int]$Width = 1920,
        [int]$Height = 1080,
        [int]$Fps = 60,
        [int]$BitrateMbps = 12,
        [int]$Gop = 120,
        [int]$VbvDivisor = 6
    )
    $br = "${BitrateMbps}M"
    $bufKb = [Math]::Max(512, [int]($BitrateMbps * 1000 / [Math]::Max(1, $VbvDivisor)))
    $buf = "${bufKb}k"

    $commonIn = '-hide_banner -loglevel error -nostdin -fflags +nobuffer+flush_packets -flags low_delay -max_delay 0'
    $commonOut = '-an -fps_mode vfr -flush_packets 1 -f h264 pipe:1'

    switch ($Mode) {
        'd3d11-nvenc' {
            $in = "-f lavfi -i `"ddagrab=output_idx=${OutputIdx}:framerate=${Fps}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra`""
            $vf = "-vf `"hwupload_cuda,scale_cuda=${Width}:${Height}:format=nv12`""
            $enc = "-c:v h264_nvenc -preset p1 -tune ull -zerolatency 1 -delay 0 -bf 0 -rc cbr -b:v $br -maxrate $br -bufsize $buf -g $Gop -aud 1"
            return "$commonIn $in $vf $enc $commonOut"
        }
        'qsv-zc' {
            if ($AdapterVendorId -eq 0x8086) {
                $in = "-f lavfi -i `"ddagrab=output_idx=${OutputIdx}:framerate=${Fps}:draw_mouse=1:dup_frames=1,hwmap=derive_device=qsv:extra_hw_frames=16,vpp_qsv=w=${Width}:h=${Height}:format=nv12`""
                $enc = "-c:v h264_qsv -preset veryfast -async_depth 1 -bf 0 -low_delay_brc 1 -look_ahead 0 -b:v $br -maxrate $br -bufsize $buf -g $Gop -aud 1"
                return "$commonIn $in $enc $commonOut"
            } else {
                $in = "-f lavfi -i `"ddagrab=output_idx=${OutputIdx}:framerate=${Fps}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,scale=${Width}:${Height}`""
                $enc = "-pix_fmt nv12 -c:v h264_qsv -preset veryfast -async_depth 1 -bf 0 -low_delay_brc 1 -look_ahead 0 -b:v $br -maxrate $br -bufsize $buf -g $Gop -aud 1"
                return "$commonIn $in $enc $commonOut"
            }
        }
        'amf-d3d11' {
            $in = "-f lavfi -i `"ddagrab=output_idx=${OutputIdx}:framerate=${Fps}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,scale=${Width}:${Height}`""
            $enc = "-pix_fmt nv12 -c:v h264_amf -usage ultralowlatency -quality speed -rc cbr -b:v $br -maxrate $br -bufsize $buf -g $Gop -aud 1"
            return "$commonIn $in $enc $commonOut"
        }
        'cpu-x264' {
            $in = "-f lavfi -i `"ddagrab=output_idx=${OutputIdx}:framerate=${Fps}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,scale=${Width}:${Height}`""
            $enc = "-pix_fmt yuv420p -c:v libx264 -preset ultrafast -tune zerolatency -profile:v baseline -level 4.2 -bf 0 -x264-params `"rc-lookahead=0:sync-lookahead=0:sliced-threads=1`" -b:v $br -maxrate $br -bufsize $buf -g $Gop -aud 1"
            return "$commonIn $in $enc $commonOut"
        }
    }
}

function Find-N3Device([string]$AdbExe) {
    $devRes = Invoke-AdbRaw $AdbExe @('devices', '-l')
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
    $idRes = Invoke-AdbRaw $AdbExe @('-s', $serial, 'shell', 'id; getprop ro.product.device; getprop dji.prop.external_version')
    if ($idRes.ExitCode -ne 0 -or $idRes.Output -notmatch 'uid=0' -or $idRes.Output -notmatch 'e3t_zv300') {
        throw "Target $serial is not a rooted e3t_zv300:`n$($idRes.Output)"
    }
    $fwMatch = [regex]::Match($idRes.Output, '\b\d{2}\.\d{2}\.\d{2}\.?\d{2}\b')
    $fwVer = if ($fwMatch.Success) { $fwMatch.Value } else { 'unknown' }
    return [PSCustomObject]@{
        Serial   = $serial
        Firmware = $fwVer
    }
}

function Sync-N3Receiver([string]$AdbExe, [string]$Serial, [string]$RxLocal, [string]$RxManifest, [string]$RemoteDir, [string]$RemoteRx) {
    $manifestLine = Get-Content -LiteralPath $RxManifest | Where-Object { $_ -match '\bn3_video0_rx$' } | Select-Object -First 1
    if (-not $manifestLine) { throw "n3_video0_rx entry missing from $RxManifest" }
    $wantSha = (($manifestLine.Trim() -split '\s+')[0]).ToLower()
    $localSha = (Get-FileHash -LiteralPath $RxLocal -Algorithm SHA256).Hash.ToLower()
    if ($wantSha -ne $localSha) { throw "n3_video0_rx SHA-256 mismatch: local=$localSha manifest=$wantSha" }

    [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "mkdir -p $RemoteDir && chcon -h u:object_r:system_data_file:s0 /data/local/tmp $RemoteDir"))
    $remShaRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "sha256sum $RemoteRx 2>/dev/null | cut -d' ' -f1")
    $remSha = if ($remShaRes.ExitCode -eq 0) { $remShaRes.Output.Trim().ToLower() } else { '' }
    if ($remSha -ne $wantSha) {
        $pushRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'push', $RxLocal, $RemoteRx)
        if ($pushRes.ExitCode -ne 0) { throw "adb push failed: $($pushRes.Output)" }
        $chkRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "chmod 755 $RemoteRx && chcon -h u:object_r:system_data_file:s0 $RemoteRx && sha256sum $RemoteRx")
        if ($chkRes.ExitCode -ne 0 -or $chkRes.Output.ToLower() -notmatch [regex]::Escape($wantSha)) {
            throw "Remote SHA-256 verification failed: $($chkRes.Output)"
        }
    } else {
        [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "chmod 755 $RemoteRx && chcon -h u:object_r:system_data_file:s0 $RemoteRx"))
    }
    return $wantSha.Substring(0, 12)
}

function Stop-N3StockUi([string]$AdbExe, [string]$Serial) {
    [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
    Start-Sleep -Milliseconds 300
    [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))

    $stopRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'setprop dji.glasses_service 0; rm -f /data/local/tmp/odji/glasses_start')
    if ($stopRes.ExitCode -ne 0) { throw "setprop dji.glasses_service 0 failed: $($stopRes.Output)" }

    $stopped = $false
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        $st = (Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'getprop init.svc.dji_glasses')).Output.Trim()
        $mb = (Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'grep -c 0x1c00 /proc/net/unix 2>/dev/null')).Output.Trim()
        if ($st -eq 'stopped' -and ($mb -eq '0' -or $mb -eq '')) {
            $stopped = $true
            break
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $stopped) { throw 'Timed out waiting for init.svc.dji_glasses=stopped' }
    Start-Sleep -Seconds 1
}

function Start-N3Receiver {
    param(
        [string]$AdbExe,
        [string]$Serial,
        [string]$RemoteRx,
        [string]$RemoteLog,
        [int]$Port,
        [int]$Width,
        [int]$Height,
        [int]$NFrames = 6,
        [int]$MaxQueued = 2,
        [int]$ReconnectGraceMs = 12000,
        [switch]$NoHud
    )
    $portHex = '{0:X4}' -f $Port
    $hudFlag = if ($NoHud) { '' } else { ' --hud' }
    $graceFlag = if ($ReconnectGraceMs -gt 0) { " --reconnect-grace-ms $ReconnectGraceMs" } else { '' }
    $launchCmd = "nohup $RemoteRx --port $Port --width $Width --height $Height --nframes $NFrames --max-queued $MaxQueued$graceFlag$hudFlag > $RemoteLog 2>&1 </dev/null &"
    $goRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', $launchCmd)
    if ($goRes.ExitCode -ne 0) { throw "Failed to launch receiver: $($goRes.Output)" }

    $start = Get-Date
    $deadline = $start.AddSeconds(12)
    while ((Get-Date) -lt $deadline) {
        $tcpRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "grep -i ':$portHex .* 0A ' /proc/net/tcp /proc/net/tcp6 2>/dev/null")
        if ($tcpRes.ExitCode -eq 0 -and $tcpRes.Output) {
            return
        }
        if (((Get-Date) - $start).TotalSeconds -ge 1.5) {
            $alive = (Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'pgrep -x n3_video0_rx 2>/dev/null')).Output
            if (-not $alive) {
                $tail = (Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "tail -n 25 $RemoteLog 2>&1")).Output
                throw "n3_video0_rx exited before LISTEN:`n$tail"
            }
        }
        Start-Sleep -Milliseconds 300
    }
    throw "Timed out waiting for port $Port LISTEN"
}

function Stop-N3ReceiverAndRestoreUi([string]$AdbExe, [string]$Serial, [int]$Port, [bool]$DidForward, [bool]$RestoreUi) {
    try {
        [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "pkill -f '[n]3_v0_restore' 2>/dev/null; pkill -x n3_video0_rx 2>/dev/null || true"))
        Start-Sleep -Milliseconds 300
        [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'pkill -9 -x n3_video0_rx 2>/dev/null || true'))
    } catch {}
    if ($DidForward) {
        try { [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'forward', '--remove', "tcp:$Port")) } catch {}
    }
    if ($RestoreUi) {
        try {
            [void](Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'setprop dji.glasses_service 1'))
            $deadline = (Get-Date).AddSeconds(5)
            $ui = ''
            while ((Get-Date) -lt $deadline) {
                $ui = (Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', 'getprop init.svc.dji_glasses')).Output.Trim()
                if ($ui -eq 'running') { break }
                Start-Sleep -Milliseconds 250
            }
            return $ui
        } catch {}
    }
    return ''
}

function Resolve-N3Transport([string]$AdbExe, [string]$Serial, [string]$RndisHost, [int]$Port, [switch]$UsbAdbOnly) {
    if (-not $UsbAdbOnly) {
        & ping.exe -n 1 -w 500 $RndisHost >$null 2>&1
        if ($LASTEXITCODE -eq 0) {
            return [PSCustomObject]@{ Host = $RndisHost; Label = 'RNDIS 低延迟'; DidForward = $false }
        }
    }
    $fwdRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'forward', "tcp:$Port", "tcp:$Port")
    if ($fwdRes.ExitCode -ne 0) { throw "adb forward failed: $($fwdRes.Output)" }
    return [PSCustomObject]@{ Host = '127.0.0.1'; Label = 'USB ADB 转发'; DidForward = $true }
}

function Test-N3VirtualDisplayReady {
    try {
        $devs = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction Stop
        foreach ($d in $devs) {
            if (($d.Name -match 'Virtual Display|IddSampleDriver|VDD' -or $d.PNPDeviceID -match '^ROOT\\DISPLAY') -and $d.Status -eq 'OK') {
                return $true
            }
        }
    } catch {}
    return $false
}

function Set-N3ProjectionMode {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('internal', 'clone', 'extend', 'external')]
        [string]$Mode,
        [int]$Width = 1920,
        [int]$Height = 1080,
        [int]$Fps = 60,
        [int]$TimeoutSec = 6
    )

    if ($Mode -in @('extend', 'external')) {
        if (-not (Test-N3VirtualDisplayReady)) {
            throw '未检测到正常运行的 Virtual Display Driver 虚拟显示器，已阻止切换到扩展/仅第二屏模式以防止黑屏。'
        }
    }

    & DisplaySwitch.exe "/$Mode"
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $picked = $null

    while ((Get-Date) -lt $deadline) {
        $outs = [N3DisplayHelper]::GetDesktopOutputs()
        if ($outs -and $outs.Count -gt 0) {
            switch ($Mode) {
                'internal' {
                    $picked = $outs | Where-Object { $_.IsPrimary } | Select-Object -First 1
                    if (-not $picked) { $picked = $outs | Select-Object -First 1 }
                    if ($outs.Count -eq 1) { break }
                }
                'clone' {
                    $picked = $outs | Where-Object { $_.IsPrimary } | Select-Object -First 1
                    if (-not $picked) { $picked = $outs | Select-Object -First 1 }
                    if ($picked) { break }
                }
                'extend' {
                    $sec = $outs | Where-Object { -not $_.IsPrimary }
                    if ($sec) {
                        $picked = $sec | Where-Object { $_.Width -eq $Width -and $_.Height -eq $Height } | Select-Object -First 1
                        if (-not $picked) { $picked = $sec | Select-Object -First 1 }
                        break
                    }
                }
                'external' {
                    if ($outs.Count -eq 1) {
                        $only = $outs[0]
                        if ($only.Width -eq $Width -and $only.Height -eq $Height) {
                            $picked = $only
                            break
                        }
                        # Also accept non-native laptop panel (e.g. if laptop is 2560x1600)
                        if ($only.Width -ne 2560 -or $only.Height -ne 1600) {
                            $picked = $only
                            break
                        }
                    }
                }
            }
        }
        Start-Sleep -Milliseconds 350
    }

    if (-not $picked) {
        $outsFinal = [N3DisplayHelper]::GetDesktopOutputs()
        if ($Mode -eq 'internal' -and $outsFinal.Count -gt 0) {
            $picked = $outsFinal | Select-Object -First 1
        } elseif ($Mode -eq 'external' -and $outsFinal.Count -eq 1) {
            $picked = $outsFinal[0]
        } else {
            throw "切换投影模式 /$Mode 超时，当前活动显示器数量=$($outsFinal.Count)"
        }
    }

    if ($Mode -in @('extend', 'external')) {
        if ($picked.Width -ne $Width -or $picked.Height -ne $Height -or $picked.RefreshHz -ne $Fps) {
            [void][N3DisplayHelper]::SetResolution($picked.DeviceName, $Width, $Height, $Fps)
            Start-Sleep -Milliseconds 700
            $outsAfter = [N3DisplayHelper]::GetDesktopOutputs()
            $ref = $outsAfter | Where-Object { $_.DeviceName -eq $picked.DeviceName } | Select-Object -First 1
            if ($ref) { $picked = $ref }
        }
    }

    $allScreens = [System.Windows.Forms.Screen]::AllScreens
    $priScreen = [System.Windows.Forms.Screen]::PrimaryScreen
    $secScreen = $allScreens | Where-Object { -not $_.Primary } | Select-Object -First 1
    $virtBounds = if ($Mode -eq 'external' -or -not $secScreen) { $priScreen.Bounds } else { $secScreen.Bounds }

    return [PSCustomObject]@{
        Mode          = $Mode
        Output        = $picked
        PrimaryBounds = $priScreen.Bounds
        VirtualBounds = $virtBounds
    }
}

function Start-N3ExternalWatchdog {
    param(
        [int]$ParentPid = $PID
    )
    $flagFile = Join-Path $env:TEMP "n3_watchdog_${ParentPid}.stop"
    if (Test-Path -LiteralPath $flagFile) {
        Remove-Item -LiteralPath $flagFile -Force -ErrorAction SilentlyContinue
    }
    $cmd = @"
`$parentPid = $ParentPid
`$flag = '$flagFile'
try {
    `$p = Get-Process -Id `$parentPid -ErrorAction SilentlyContinue
    if (`$p) { `$p.WaitForExit() }
} catch {}
if (-not (Test-Path -LiteralPath `$flag)) {
    try { & DisplaySwitch.exe /internal } catch {}
} else {
    Remove-Item -LiteralPath `$flag -Force -ErrorAction SilentlyContinue
}
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-WindowStyle','Hidden','-EncodedCommand',$encoded -PassThru -WindowStyle Hidden
    return [PSCustomObject]@{
        Process  = $proc
        FlagFile = $flagFile
    }
}

function Stop-N3ExternalWatchdog {
    param(
        $Watchdog
    )
    if (-not $Watchdog) { return }
    try {
        if ($Watchdog.FlagFile) {
            Set-Content -LiteralPath $Watchdog.FlagFile -Value 'ok' -Force -ErrorAction SilentlyContinue
        }
        if ($Watchdog.Process -and -not $Watchdog.Process.HasExited) {
            [void]$Watchdog.Process.WaitForExit(1500)
        }
    } catch {}
}

function Test-N3ReceiverListening {
    param(
        [string]$AdbExe,
        [string]$Serial,
        [int]$Port = 5572
    )
    $portHex = '{0:X4}' -f $Port
    $tcpRes = Invoke-AdbRaw $AdbExe @('-s', $Serial, 'shell', "grep -i ':$portHex .* 0A ' /proc/net/tcp /proc/net/tcp6 2>/dev/null")
    return ($tcpRes.ExitCode -eq 0 -and [bool]$tcpRes.Output)
}

function Restart-N3ReceiverIfNeeded {
    param(
        [string]$AdbExe,
        [string]$Serial,
        [string]$RemoteRx,
        [string]$RemoteLog,
        [int]$Port = 5572,
        [int]$Width = 1920,
        [int]$Height = 1080,
        [int]$NFrames = 6,
        [int]$MaxQueued = 2,
        [int]$ReconnectGraceMs = 12000,
        [switch]$NoHud
    )
    if (Test-N3ReceiverListening -AdbExe $AdbExe -Serial $Serial -Port $Port) {
        return $false
    }
    Start-N3Receiver -AdbExe $AdbExe -Serial $Serial -RemoteRx $RemoteRx -RemoteLog $RemoteLog -Port $Port -Width $Width -Height $Height -NFrames $NFrames -MaxQueued $MaxQueued -ReconnectGraceMs $ReconnectGraceMs -NoHud:$NoHud
    return $true
}
