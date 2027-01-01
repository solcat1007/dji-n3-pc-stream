# Shared controller & Win32 desktop interaction engine for DJI Goggles N3.
# Supports:
#   1. DJI RC Motion 3 (rc221, USB 2CA3:1021 MI_00 via WinUSB + libusb-1.0.dll + DUML v1)
#   2. XInput controllers (Xbox / virtual ViGEm pads)
#   3. WinMM joysticks (DirectInput / generic USB gamepads)
# Includes Win32 SendInput mouse/media control & borderless gaze/trigger window grab-and-drag.

$script:N3ControllerTypesLoaded = $false

function Initialize-N3ControllerTypes {
    if ($script:N3ControllerTypesLoaded) { return }
    if (-not ('N3DumlCodec' -as [type])) {
        $cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public struct N3DumlFrame {
    public byte Sender;
    public byte Receiver;
    public ushort Seq;
    public byte CmdType;
    public byte CmdSet;
    public byte CmdId;
    public byte[] Payload;
}

public static class N3DumlCodec {
    public const byte SYNC = 0x55;
    public const byte VERSION_V1 = 0x01;

    public static byte Crc8(byte[] data, int offset, int len) {
        int c = 0x77;
        for (int i = 0; i < len; i++) {
            c ^= data[offset + i];
            for (int b = 0; b < 8; b++) {
                c = (c & 1) != 0 ? ((c >> 1) ^ 0x8C) : (c >> 1);
            }
        }
        return (byte)(c & 0xFF);
    }

    public static ushort Crc16(byte[] data, int offset, int len) {
        int c = 0x3692;
        for (int i = 0; i < len; i++) {
            c ^= data[offset + i];
            for (int b = 0; b < 8; b++) {
                c = (c & 1) != 0 ? ((c >> 1) ^ 0x8408) : (c >> 1);
            }
        }
        return (ushort)(c & 0xFFFF);
    }

    public static byte[] EncodeFrame(byte sender, byte receiver, ushort seq, byte cmdType, byte cmdSet, byte cmdId, byte[] payload) {
        int plen = payload == null ? 0 : payload.Length;
        int total = plen + 13;
        byte[] f = new byte[total];
        f[0] = SYNC;
        f[1] = (byte)(total & 0xFF);
        f[2] = (byte)(((total >> 8) & 0x03) | (VERSION_V1 << 2));
        f[3] = Crc8(f, 0, 3);
        f[4] = sender;
        f[5] = receiver;
        f[6] = (byte)(seq & 0xFF);
        f[7] = (byte)((seq >> 8) & 0xFF);
        f[8] = cmdType;
        f[9] = cmdSet;
        f[10] = cmdId;
        if (plen > 0) Buffer.BlockCopy(payload, 0, f, 11, plen);
        ushort c16 = Crc16(f, 0, total - 2);
        f[total - 2] = (byte)(c16 & 0xFF);
        f[total - 1] = (byte)((c16 >> 8) & 0xFF);
        return f;
    }

    public static bool TryDecodeStream(List<byte> buffer, out N3DumlFrame frame) {
        frame = new N3DumlFrame();
        while (buffer.Count >= 13) {
            int idx = buffer.IndexOf(SYNC);
            if (idx < 0) {
                buffer.Clear();
                return false;
            }
            if (idx > 0) buffer.RemoveRange(0, idx);
            if (buffer.Count < 4) return false;
            int total = buffer[1] | ((buffer[2] & 0x03) << 8);
            int ver = (buffer[2] >> 2) & 0x3F;
            if (total < 13 || total > 1023 || ver != VERSION_V1) {
                buffer.RemoveAt(0);
                continue;
            }
            byte[] arr = new byte[Math.Min(buffer.Count, total)];
            buffer.CopyTo(0, arr, 0, arr.Length);
            if (Crc8(arr, 0, 3) != arr[3]) {
                buffer.RemoveAt(0);
                continue;
            }
            if (buffer.Count < total) return false;
            ushort got = (ushort)(arr[total - 2] | (arr[total - 1] << 8));
            ushort want = Crc16(arr, 0, total - 2);
            if (got != want) {
                buffer.RemoveAt(0);
                continue;
            }
            int plen = total - 13;
            byte[] pl = new byte[plen];
            if (plen > 0) Buffer.BlockCopy(arr, 11, pl, 0, plen);
            frame = new N3DumlFrame {
                Sender = arr[4],
                Receiver = arr[5],
                Seq = (ushort)(arr[6] | (arr[7] << 8)),
                CmdType = arr[8],
                CmdSet = arr[9],
                CmdId = arr[10],
                Payload = pl
            };
            buffer.RemoveRange(0, total);
            return true;
        }
        return false;
    }

    public static string ToHex(byte[] b) {
        if (b == null || b.Length == 0) return "";
        var sb = new StringBuilder(b.Length * 2);
        for (int i = 0; i < b.Length; i++) sb.Append(b[i].ToString("x2"));
        return sb.ToString();
    }
}

public sealed class N3ControllerState {
    public bool Connected;
    public string SourceName = "未连接";
    public string StatusText = "未检测到手柄";
    public double StickX;       // -1..+1
    public double StickY;       // -1..+1
    public double RightX;       // -1..+1
    public double RightY;       // -1..+1
    public double Trigger;      // 0..1
    public int WheelDelta;      // -1, 0, +1
    public bool BtnPrimary;     // Trigger click / A / Grab-Drag
    public bool BtnSecondary;   // Lock/Back / B / Right-Click
    public bool BtnMode;        // Mode / X
    public bool BtnLock;        // Lock / Y
    public bool BtnAux1;        // LB / Throw window
    public bool BtnAux2;        // RB / Toggle mode
    public bool HasImu;
    public double ImuYaw;
    public double ImuPitch;
    public double ImuRoll;
    public int RawAxis0;
    public int RawAxis1;
    public int RawAxis2;
    public int Center0;
    public int Center1;
    public int Center2;
    public int Delta0;
    public int Delta1;
    public int Delta2;
    public int BatteryPct = -1;
    public double SampleHz;
    public string LastPushSummary = "";
}

public sealed class N3Motion3Client : IDisposable {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibrary(string lpFileName);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern int libusb_init(out IntPtr ctx);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern void libusb_exit(IntPtr ctx);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern IntPtr libusb_open_device_with_vid_pid(IntPtr ctx, ushort vid, ushort pid);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern void libusb_close(IntPtr dev_handle);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern int libusb_claim_interface(IntPtr dev_handle, int interface_number);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern int libusb_release_interface(IntPtr dev_handle, int interface_number);
    [DllImport("libusb-1.0.dll", CallingConvention = CallingConvention.StdCall)]
    static extern int libusb_bulk_transfer(IntPtr dev_handle, byte endpoint, byte[] data, int length, out int actual_length, uint timeout);

    readonly string _dllPath;
    readonly object _lock = new object();
    Thread _thread;
    volatile bool _stop;
    volatile bool _recalibrate;
    N3ControllerState _state = new N3ControllerState();

    // Calibration baselines & observed dynamic range
    bool _calDone;
    int _calSamples;
    long _sum0, _sum1, _sum2;
    int _center0 = 1633, _center1 = 1603, _center2 = 1497;
    int _span0 = 260, _span1 = 260, _span2 = 260;

    // Auto-learn trigger axis state
    volatile bool _learningTrigger;
    long _learnEndTick;
    int _learnBestAxis = -1;
    int _learnBestDelta;
    volatile int _lastLearnedAxis = -1;

    // Axis role mapping: 0=A0=X,A1=Y,A2=Trig | 1=A0=X,A2=Y,A1=Trig | 2=A1=X,A2=Y,A0=Trig
    public int AxisMapMode { get; set; }
    public double TriggerClickThreshold { get; set; }
    public double Deadzone { get; set; }
    public bool IsLearningTrigger { get { return _learningTrigger; } }
    public int LastLearnedTriggerAxis { get { return _lastLearnedAxis; } }

    public N3Motion3Client(string libusbDllPath) {
        _dllPath = libusbDllPath;
        TriggerClickThreshold = 0.22;
        Deadzone = 0.06;
        AxisMapMode = 0;
    }

    public void RecalibrateCenter() {
        _recalibrate = true;
    }

    public void StartAutoLearnTrigger(int durationMs) {
        _learnBestAxis = -1;
        _learnBestDelta = 0;
        _lastLearnedAxis = -1;
        _learnEndTick = Environment.TickCount + Math.Max(1000, durationMs);
        _learningTrigger = true;
    }

    public void SetTriggerAxis(int axisIdx) {
        if (axisIdx == 2) AxisMapMode = 0;
        else if (axisIdx == 1) AxisMapMode = 1;
        else if (axisIdx == 0) AxisMapMode = 2;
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
        if (_thread != null && _thread.IsAlive) _thread.Join(1200);
    }

    public N3ControllerState Snapshot() {
        lock (_lock) {
            return new N3ControllerState {
                Connected = _state.Connected,
                SourceName = _state.SourceName,
                StatusText = _state.StatusText,
                StickX = _state.StickX,
                StickY = _state.StickY,
                RightX = _state.RightX,
                RightY = _state.RightY,
                Trigger = _state.Trigger,
                WheelDelta = _state.WheelDelta,
                BtnPrimary = _state.BtnPrimary,
                BtnSecondary = _state.BtnSecondary,
                BtnMode = _state.BtnMode,
                BtnLock = _state.BtnLock,
                BtnAux1 = _state.BtnAux1,
                BtnAux2 = _state.BtnAux2,
                HasImu = _state.HasImu,
                ImuYaw = _state.ImuYaw,
                ImuPitch = _state.ImuPitch,
                ImuRoll = _state.ImuRoll,
                RawAxis0 = _state.RawAxis0,
                RawAxis1 = _state.RawAxis1,
                RawAxis2 = _state.RawAxis2,
                Center0 = _state.Center0,
                Center1 = _state.Center1,
                Center2 = _state.Center2,
                Delta0 = _state.Delta0,
                Delta1 = _state.Delta1,
                Delta2 = _state.Delta2,
                BatteryPct = _state.BatteryPct,
                SampleHz = _state.SampleHz,
                LastPushSummary = _state.LastPushSummary
            };
        }
    }

    static double NormSigned(int raw, int center, int span, double dz) {
        double v = (raw - center) / (double)Math.Max(120, span);
        if (v > 1.0) v = 1.0;
        if (v < -1.0) v = -1.0;
        if (Math.Abs(v) < dz) return 0.0;
        return (Math.Abs(v) - dz) / (1.0 - dz) * Math.Sign(v);
    }

    static double NormTrigger(int raw, int rest, int span, double dz) {
        double v = Math.Abs(raw - rest) / (double)Math.Max(120, span);
        if (v > 1.0) v = 1.0;
        if (v < dz) return 0.0;
        return (v - dz) / (1.0 - dz);
    }

    void Loop() {
        try {
            if (string.IsNullOrEmpty(_dllPath) || !System.IO.File.Exists(_dllPath)) {
                lock (_lock) { _state.StatusText = "未找到 libusb-1.0.dll"; }
                return;
            }
            if (LoadLibrary(_dllPath) == IntPtr.Zero) {
                lock (_lock) { _state.StatusText = "加载 libusb-1.0.dll 失败"; }
                return;
            }
        } catch (Exception ex) {
            lock (_lock) { _state.StatusText = "libusb 错误: " + ex.Message; }
            return;
        }

        IntPtr ctx;
        if (libusb_init(out ctx) != 0) {
            lock (_lock) { _state.StatusText = "libusb 初始化失败"; }
            return;
        }

        try {
            byte[] rbuf = new byte[1024];
            var acc = new List<byte>(2048);
            ushort seq = 1;

            while (!_stop) {
                IntPtr h = libusb_open_device_with_vid_pid(ctx, 0x2CA3, 0x1021);
                if (h == IntPtr.Zero) {
                    lock (_lock) {
                        _state.Connected = false;
                        _state.SourceName = "未连接";
                        _state.StatusText = "未检测到 RC Motion 3 (2CA3:1021) 或未绑定 WinUSB";
                    }
                    Thread.Sleep(800);
                    continue;
                }

                try {
                    if (libusb_claim_interface(h, 0) != 0) {
                        lock (_lock) {
                            _state.Connected = false;
                            _state.StatusText = "RC Motion 3 接口 MI_00 被占用";
                        }
                        Thread.Sleep(800);
                        continue;
                    }

                    try {
                        acc.Clear();
                        _calDone = false;
                        _calSamples = 0;
                        _sum0 = 0; _sum1 = 0; _sum2 = 0;
                        int rateCount = 0;
                        long rateT0 = Environment.TickCount;
                        int failCount = 0;

                        lock (_lock) {
                            _state.Connected = true;
                            _state.SourceName = "DJI RC Motion 3 (DUML)";
                            _state.StatusText = "已连接，正在读取摇杆/扳机遥测...";
                        }

                        while (!_stop) {
                            if (_recalibrate) {
                                _recalibrate = false;
                                _calDone = false;
                                _calSamples = 0;
                                _sum0 = 0; _sum1 = 0; _sum2 = 0;
                            }

                            byte[] tx = N3DumlCodec.EncodeFrame(0x0A, 0x06, seq++, 0x40, 0x06, 0xF5, null);
                            int sent;
                            int wrc = libusb_bulk_transfer(h, 0x01, tx, tx.Length, out sent, 40);
                            if (wrc != 0) {
                                failCount++;
                                if (failCount >= 5) break;
                            }

                            int got;
                            int rrc = libusb_bulk_transfer(h, 0x81, rbuf, rbuf.Length, out got, 28);
                            if (rrc == 0 && got > 0) {
                                failCount = 0;
                                for (int i = 0; i < got; i++) acc.Add(rbuf[i]);
                                if (acc.Count > 4096) acc.RemoveRange(0, acc.Count - 1024);

                                N3DumlFrame f;
                                while (N3DumlCodec.TryDecodeStream(acc, out f)) {
                                    if (f.CmdSet == 0x06 && f.CmdId == 0xF5 && f.Payload.Length >= 7) {
                                        int a0 = f.Payload[1] | (f.Payload[2] << 8);
                                        int a1 = f.Payload[3] | (f.Payload[4] << 8);
                                        int a2 = f.Payload[5] | (f.Payload[6] << 8);

                                        int d0 = a0 - _center0;
                                        int d1 = a1 - _center1;
                                        int d2 = a2 - _center2;
                                        int ad0 = Math.Abs(d0);
                                        int ad1 = Math.Abs(d1);
                                        int ad2 = Math.Abs(d2);

                                        if (!_calDone) {
                                            _sum0 += a0; _sum1 += a1; _sum2 += a2;
                                            _calSamples++;
                                            if (_calSamples >= 10) {
                                                _center0 = (int)(_sum0 / _calSamples);
                                                _center1 = (int)(_sum1 / _calSamples);
                                                _center2 = (int)(_sum2 / _calSamples);
                                                _calDone = true;
                                            }
                                        } else {
                                            if (ad0 > _span0 && ad0 < 2500) _span0 = ad0;
                                            if (ad1 > _span1 && ad1 < 2500) _span1 = ad1;
                                            if (ad2 > _span2 && ad2 < 2500) _span2 = ad2;

                                            if (_learningTrigger) {
                                                if (ad0 > 60 && ad0 > _learnBestDelta) { _learnBestDelta = ad0; _learnBestAxis = 0; }
                                                if (ad1 > 60 && ad1 > _learnBestDelta) { _learnBestDelta = ad1; _learnBestAxis = 1; }
                                                if (ad2 > 60 && ad2 > _learnBestDelta) { _learnBestDelta = ad2; _learnBestAxis = 2; }
                                                if (_learnBestAxis >= 0 && _learnBestDelta >= 120) {
                                                    SetTriggerAxis(_learnBestAxis);
                                                    _lastLearnedAxis = _learnBestAxis;
                                                    _learningTrigger = false;
                                                } else if (Environment.TickCount - _learnEndTick >= 0) {
                                                    if (_learnBestAxis >= 0) {
                                                        SetTriggerAxis(_learnBestAxis);
                                                        _lastLearnedAxis = _learnBestAxis;
                                                    }
                                                    _learningTrigger = false;
                                                }
                                            }
                                        }

                                        double sx, sy, trig;
                                        if (AxisMapMode == 1) {
                                            sx = NormSigned(a0, _center0, _span0, Deadzone);
                                            sy = NormSigned(a2, _center2, _span2, Deadzone);
                                            trig = NormTrigger(a1, _center1, _span1, Deadzone);
                                        } else if (AxisMapMode == 2) {
                                            sx = NormSigned(a1, _center1, _span1, Deadzone);
                                            sy = NormSigned(a2, _center2, _span2, Deadzone);
                                            trig = NormTrigger(a0, _center0, _span0, Deadzone);
                                        } else {
                                            sx = NormSigned(a0, _center0, _span0, Deadzone);
                                            sy = NormSigned(a1, _center1, _span1, Deadzone);
                                            trig = NormTrigger(a2, _center2, _span2, Deadzone);
                                        }

                                        lock (_lock) {
                                            _state.RawAxis0 = a0;
                                            _state.RawAxis1 = a1;
                                            _state.RawAxis2 = a2;
                                            _state.Center0 = _center0;
                                            _state.Center1 = _center1;
                                            _state.Center2 = _center2;
                                            _state.Delta0 = d0;
                                            _state.Delta1 = d1;
                                            _state.Delta2 = d2;
                                            _state.StickX = sx;
                                            _state.StickY = sy;
                                            _state.Trigger = trig;
                                            _state.BtnPrimary = (trig >= TriggerClickThreshold);
                                            _state.StatusText = "DUML 实时接收中";
                                        }
                                        rateCount++;
                                    } else if (f.CmdSet == 0x06 && f.CmdId == 0x1E && f.Payload.Length >= 5) {
                                        lock (_lock) { _state.BatteryPct = f.Payload[4]; }
                                    } else if (!(f.CmdSet == 0x00 && (f.CmdId == 0x81 || f.CmdId == 0x82))) {
                                        string sum = string.Format("{0:x2}/{1:x2} [{2}B] {3}", f.CmdSet, f.CmdId, f.Payload.Length, N3DumlCodec.ToHex(f.Payload));
                                        lock (_lock) { _state.LastPushSummary = sum; }
                                    }
                                }
                            } else if (rrc != -7) { // -7 == LIBUSB_ERROR_TIMEOUT
                                failCount++;
                                if (failCount >= 8) break;
                            }

                            long now = Environment.TickCount;
                            if (now - rateT0 >= 1000) {
                                double hz = rateCount * 1000.0 / Math.Max(1, now - rateT0);
                                lock (_lock) { _state.SampleHz = hz; }
                                rateCount = 0;
                                rateT0 = now;
                            }
                            Thread.Sleep(10);
                        }
                    } finally {
                        libusb_release_interface(h, 0);
                    }
                } finally {
                    libusb_close(h);
                }
            }
        } finally {
            libusb_exit(ctx);
        }
    }

    public void Dispose() { Stop(); }
}

public sealed class N3InputUnified : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    struct XINPUT_GAMEPAD {
        public ushort wButtons;
        public byte bLeftTrigger, bRightTrigger;
        public short sThumbLX, sThumbLY, sThumbRX, sThumbRY;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct XINPUT_STATE {
        public uint dwPacketNumber;
        public XINPUT_GAMEPAD Gamepad;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JOYINFOEX {
        public uint dwSize, dwFlags, dwXpos, dwYpos, dwZpos, dwRpos, dwUpos, dwVpos, dwButtons, dwButtonNumber, dwPOV, dwReserved1, dwReserved2;
    }

    [DllImport("xinput1_4.dll")] static extern uint XInputGetState(uint dwUserIndex, ref XINPUT_STATE pState);
    [DllImport("winmm.dll")] static extern uint joyGetNumDevs();
    [DllImport("winmm.dll")] static extern uint joyGetPosEx(uint uJoyID, ref JOYINFOEX pji);

    readonly N3Motion3Client _motion3;

    public N3Motion3Client Motion3 { get { return _motion3; } }

    public N3InputUnified(string libusbDllPath) {
        _motion3 = new N3Motion3Client(libusbDllPath);
    }

    public void Start() { _motion3.Start(); }
    public void Stop() { _motion3.Stop(); }

    static double NormShort(short v, double dz) {
        double d = v / 32767.0;
        if (Math.Abs(d) < dz) return 0.0;
        return (Math.Abs(d) - dz) / (1.0 - dz) * Math.Sign(d);
    }

    public N3ControllerState Poll() {
        // Priority 1: DJI RC Motion 3 (DUML via WinUSB)
        var m = _motion3.Snapshot();
        if (m.Connected) return m;

        // Priority 2: XInput (Xbox / ViGEm)
        try {
            for (uint i = 0; i < 4; i++) {
                var xs = new XINPUT_STATE();
                if (XInputGetState(i, ref xs) == 0) {
                    ushort b = xs.Gamepad.wButtons;
                    int wheel = ((b & 0x0001) != 0 ? 1 : 0) - ((b & 0x0002) != 0 ? 1 : 0);
                    double rt = xs.Gamepad.bRightTrigger / 255.0;
                    double ry = -NormShort(xs.Gamepad.sThumbRY, 0.25);
                    if (wheel == 0 && Math.Abs(ry) > 0.35) wheel = ry > 0 ? 1 : -1;
                    return new N3ControllerState {
                        Connected = true,
                        SourceName = "XInput 手柄 #" + i,
                        StatusText = "XInput 实时接收中",
                        StickX = NormShort(xs.Gamepad.sThumbLX, 0.12),
                        StickY = -NormShort(xs.Gamepad.sThumbLY, 0.12),
                        RightX = NormShort(xs.Gamepad.sThumbRX, 0.12),
                        RightY = -NormShort(xs.Gamepad.sThumbRY, 0.12),
                        Trigger = rt,
                        WheelDelta = wheel,
                        BtnPrimary = (b & 0x1000) != 0 || rt > 0.35, // A or RT
                        BtnSecondary = (b & 0x2000) != 0,            // B
                        BtnMode = (b & 0x4000) != 0,                 // X
                        BtnLock = (b & 0x8000) != 0,                 // Y
                        BtnAux1 = (b & 0x0100) != 0,                 // LB (instant grab)
                        BtnAux2 = (b & 0x0200) != 0                  // RB (throw window)
                    };
                }
            }
        } catch { }

        // Priority 3: WinMM joystick
        try {
            uint n = Math.Min(4u, joyGetNumDevs());
            var ji = new JOYINFOEX { dwSize = (uint)Marshal.SizeOf(typeof(JOYINFOEX)), dwFlags = 0xFF };
            for (uint id = 0; id < n; id++) {
                if (joyGetPosEx(id, ref ji) == 0) {
                    double ax = (ji.dwXpos - 32767.5) / 32767.5;
                    double ay = (ji.dwYpos - 32767.5) / 32767.5;
                    if (Math.Abs(ax) < 0.08) ax = 0;
                    if (Math.Abs(ay) < 0.08) ay = 0;
                    uint btns = ji.dwButtons;
                    return new N3ControllerState {
                        Connected = true,
                        SourceName = "WinMM 手柄 #" + id,
                        StatusText = "WinMM 实时接收中",
                        StickX = ax,
                        StickY = ay,
                        Trigger = (btns & 1) != 0 ? 1.0 : 0.0,
                        BtnPrimary = (btns & 1) != 0,
                        BtnSecondary = (btns & 2) != 0,
                        BtnMode = (btns & 4) != 0,
                        BtnLock = (btns & 8) != 0,
                        BtnAux1 = (btns & 16) != 0,
                        BtnAux2 = (btns & 32) != 0
                    };
                }
            }
        } catch { }

        return m;
    }

    public void Dispose() { _motion3.Dispose(); }
}

public static class N3DesktopControl {
    public const int GA_ROOT = 2;
    public const int SW_RESTORE = 9;
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOZORDER = 0x0004;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_LAYERED = 0x00080000;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int WS_EX_TOOLWINDOW = 0x00000080;

    public const ushort VK_LEFT = 0x25;
    public const ushort VK_RIGHT = 0x27;
    public const ushort VK_F = 0x46;
    public const ushort VK_VOLUME_DOWN = 0xAE;
    public const ushort VK_VOLUME_UP = 0xAF;
    public const ushort VK_MEDIA_PLAY_PAUSE = 0xB3;

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT {
        public int dx, dy;
        public uint mouseData, dwFlags, time;
        public IntPtr dwExtraInfo;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT {
        public ushort wVk, wScan;
        public uint dwFlags, time;
        public IntPtr dwExtraInfo;
    }
    [StructLayout(LayoutKind.Explicit)]
    struct INPUTUNION {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct INPUT {
        public uint type;
        public INPUTUNION U;
    }

    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT lpPoint);
    [DllImport("user32.dll")] static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT Point);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    public static void EnablePerMonitorDpiV2() {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
    }

    public static void MakeClickThroughOverlay(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero) return;
        int ex = GetWindowLong(hWnd, GWL_EXSTYLE);
        SetWindowLong(hWnd, GWL_EXSTYLE, ex | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW);
    }

    static int _lastScriptX;
    static int _lastScriptY;
    static bool _hasLastScript;
    static int _yieldUntilTick;

    public static void ResetMouseGuard() {
        _hasLastScript = false;
        _yieldUntilTick = 0;
    }

    public static bool IsYieldingToPhysicalMouse() {
        return unchecked(_yieldUntilTick - Environment.TickCount) > 0;
    }

    public static void MoveCursorInRect(int x, int y, RECT bounds) {
        int cx = Math.Max(bounds.Left, Math.Min(bounds.Right - 1, x));
        int cy = Math.Max(bounds.Top, Math.Min(bounds.Bottom - 1, y));
        SetCursorPos(cx, cy);
        _lastScriptX = cx;
        _lastScriptY = cy;
        _hasLastScript = true;
    }

    // Yields for 2500ms automatically whenever the user moves their physical mouse/touchpad.
    public static bool MoveCursorSafe(int x, int y, RECT bounds) {
        int now = Environment.TickCount;
        if (unchecked(_yieldUntilTick - now) > 0) {
            return false;
        }
        POINT cur;
        if (GetCursorPos(out cur) && _hasLastScript) {
            if (Math.Abs(cur.X - _lastScriptX) > 12 || Math.Abs(cur.Y - _lastScriptY) > 12) {
                _yieldUntilTick = unchecked(now + 2500);
                _hasLastScript = false;
                return false;
            }
        }
        MoveCursorInRect(x, y, bounds);
        return true;
    }

    static void SendMouseFlag(uint flags, uint mouseData) {
        INPUT[] inp = new INPUT[1];
        inp[0].type = 0; // INPUT_MOUSE
        inp[0].U.mi.dwFlags = flags;
        inp[0].U.mi.mouseData = mouseData;
        SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
    }

    public static void MouseLeftDown() { SendMouseFlag(0x0002, 0); }
    public static void MouseLeftUp() { SendMouseFlag(0x0004, 0); }
    public static void MouseLeftClick() { MouseLeftDown(); MouseLeftUp(); }
    public static void MouseRightClick() { SendMouseFlag(0x0008, 0); SendMouseFlag(0x0010, 0); }
    public static void MouseWheel(int delta) { SendMouseFlag(0x0800, unchecked((uint)delta)); }

    public static void SendKey(ushort vk) {
        INPUT[] inp = new INPUT[2];
        inp[0].type = 1; // INPUT_KEYBOARD
        inp[0].U.ki.wVk = vk;
        inp[1].type = 1;
        inp[1].U.ki.wVk = vk;
        inp[1].U.ki.dwFlags = 0x0002; // KEYEVENTF_KEYUP
        SendInput(2, inp, Marshal.SizeOf(typeof(INPUT)));
    }

    static bool IsExcludedWindow(IntPtr hWnd, IntPtr[] excludeHwnds) {
        if (hWnd == IntPtr.Zero) return true;
        if (excludeHwnds != null) {
            for (int i = 0; i < excludeHwnds.Length; i++) {
                if (hWnd == excludeHwnds[i]) return true;
            }
        }
        var cls = new StringBuilder(64);
        GetClassName(hWnd, cls, cls.Capacity);
        string cn = cls.ToString();
        if (cn == "Progman" || cn == "WorkerW" || cn == "Shell_TrayWnd" || cn == "Shell_SecondaryTrayWnd") {
            return true;
        }
        return false;
    }

    public static IntPtr GrabWindowAtPoint(int x, int y, IntPtr[] excludeHwnds, out RECT origRect) {
        origRect = new RECT();
        POINT pt = new POINT { X = x, Y = y };
        IntPtr hit = WindowFromPoint(pt);
        if (hit == IntPtr.Zero) return IntPtr.Zero;
        IntPtr root = GetAncestor(hit, GA_ROOT);
        if (IsExcludedWindow(root, excludeHwnds)) return IntPtr.Zero;
        if (IsZoomed(root)) {
            ShowWindow(root, SW_RESTORE);
            Thread.Sleep(40);
        }
        if (!GetWindowRect(root, out origRect)) return IntPtr.Zero;
        SetForegroundWindow(root);
        return root;
    }

    public static bool DragGrabbedWindow(IntPtr hWnd, int newX, int newY) {
        if (hWnd == IntPtr.Zero) return false;
        return SetWindowPos(hWnd, IntPtr.Zero, newX, newY, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    }

    public static bool ThrowForegroundWindowToRect(RECT target, IntPtr[] excludeHwnds) {
        IntPtr fg = GetForegroundWindow();
        if (IsExcludedWindow(fg, excludeHwnds)) return false;
        if (IsZoomed(fg)) {
            ShowWindow(fg, SW_RESTORE);
            Thread.Sleep(30);
        }
        RECT r;
        if (!GetWindowRect(fg, out r)) return false;
        int tw = Math.Max(320, target.Right - target.Left);
        int th = Math.Max(240, target.Bottom - target.Top);
        int w = Math.Min(r.Right - r.Left, (int)(tw * 0.88));
        int h = Math.Min(r.Bottom - r.Top, (int)(th * 0.88));
        int x = target.Left + (tw - w) / 2;
        int y = target.Top + (th - h) / 2;
        return SetWindowPos(fg, IntPtr.Zero, x, y, w, h, SWP_NOZORDER);
    }
}
'@
        Add-Type -TypeDefinition $cs
    }
    $script:N3ControllerTypesLoaded = $true
}
