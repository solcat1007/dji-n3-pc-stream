param(
    [string]$TargetInstanceId = '',
    [string]$LogFile = (Join-Path $PSScriptRoot 'motion3-winusb.log')
)

$ErrorActionPreference = 'Stop'

if (-not $TargetInstanceId) {
    $found = Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE 'USB\\VID_2CA3&PID_1021&MI_00%'" | Select-Object -First 1
    if (-not $found) {
        throw '未检测到 DJI RC Motion 3 (USB\VID_2CA3&PID_1021&MI_00)，请先插入手柄并开机。'
    }
    $TargetInstanceId = $found.PNPDeviceID
}

function Log([string]$m) {
    $line = "$(Get-Date -Format 'HH:mm:ss') $m"
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    Write-Output $line
}

Set-Content -LiteralPath $LogFile -Value "=== Install-Motion3-WinUsb ===" -Encoding UTF8
Log "Target: $TargetInstanceId"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Log "IsAdmin: $isAdmin"
if (-not $isAdmin) {
    throw "Must run elevated (Administrator)."
}

$cs = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class WinUsbBinder {
    public const int DIGCF_PRESENT = 0x02;
    public const int DIGCF_ALLCLASSES = 0x04;
    public const int SPDIT_CLASSDRIVER = 0x01;
    public const uint DI_ENUMSINGLEINF = 0x00010000;
    public const uint DI_FLAGSEX_ALLOWEXCLUDEDDRVS = 0x00000800;
    public const uint DI_FLAGSEX_INSTALLEDDRIVER = 0x04000000;
    public const uint DICS_FLAG_GLOBAL = 0x01;
    public const uint DIREG_DEV = 0x01;
    public const uint KEY_SET_VALUE = 0x0002;
    public const uint REG_MULTI_SZ = 7;

    [StructLayout(LayoutKind.Sequential)]
    public struct SP_DEVINFO_DATA {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct SP_DEVINSTALL_PARAMS {
        public uint cbSize;
        public uint Flags;
        public uint FlagsEx;
        public IntPtr hwndParent;
        public IntPtr InstallMsgHandler;
        public IntPtr InstallMsgHandlerContext;
        public IntPtr FileQueue;
        public IntPtr ClassInstallReserved;
        public uint Reserved;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string DriverPath;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct SP_DRVINFO_DATA {
        public uint cbSize;
        public uint DriverType;
        public IntPtr Reserved;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string Description;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string MfgName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string ProviderName;
        public long DriverDate;
        public ulong DriverVersion;
    }

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr SetupDiCreateDeviceInfoList(IntPtr ClassGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupDiOpenDeviceInfo(IntPtr DeviceInfoSet, string DeviceInstanceId, IntPtr hwndParent, uint OpenFlags, ref SP_DEVINFO_DATA DeviceInfoData);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupDiGetDeviceInstallParams(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, ref SP_DEVINSTALL_PARAMS DeviceInstallParams);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupDiSetDeviceInstallParams(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, ref SP_DEVINSTALL_PARAMS DeviceInstallParams);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern bool SetupDiBuildDriverInfoList(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, uint DriverType);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupDiEnumDriverInfo(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, uint DriverType, uint MemberIndex, ref SP_DRVINFO_DATA DriverInfoData);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupDiSetSelectedDriver(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, ref SP_DRVINFO_DATA DriverInfoData);

    [DllImport("newdev.dll", SetLastError = true)]
    public static extern bool DiInstallDevice(IntPtr hwndParent, IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, ref SP_DRVINFO_DATA DriverInfoData, uint Flags, out bool NeedReboot);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern IntPtr SetupDiOpenDevRegKey(IntPtr DeviceInfoSet, ref SP_DEVINFO_DATA DeviceInfoData, uint Scope, uint HwProfile, uint KeyType, uint samDesired);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int RegSetValueEx(IntPtr hKey, string lpValueName, int Reserved, uint dwType, byte[] lpData, int cbData);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern int RegCloseKey(IntPtr hKey);

    [DllImport("setupapi.dll", SetLastError = true)]
    public static extern bool SetupDiDestroyDeviceInfoList(IntPtr DeviceInfoSet);

    public static string BindInboxWinUsb(string instanceId, string infPath, string interfaceGuid) {
        StringBuilder sb = new StringBuilder();
        Guid usbDeviceClass = new Guid("88BAE032-5A81-49f0-BC3D-A4FF138216D6");
        IntPtr set = SetupDiCreateDeviceInfoList(IntPtr.Zero, IntPtr.Zero);
        if (set == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCreateDeviceInfoList");
        try {
            var did = new SP_DEVINFO_DATA();
            did.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiOpenDeviceInfo(set, instanceId, IntPtr.Zero, 0, ref did)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiOpenDeviceInfo");
            }

            var dip = new SP_DEVINSTALL_PARAMS();
            dip.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINSTALL_PARAMS));
            if (!SetupDiGetDeviceInstallParams(set, ref did, ref dip)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiGetDeviceInstallParams");
            }
            dip.Flags |= DI_ENUMSINGLEINF;
            dip.FlagsEx |= DI_FLAGSEX_ALLOWEXCLUDEDDRVS;
            dip.DriverPath = infPath;
            if (!SetupDiSetDeviceInstallParams(set, ref did, ref dip)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiSetDeviceInstallParams");
            }

            if (!SetupDiBuildDriverInfoList(set, ref did, SPDIT_CLASSDRIVER)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiBuildDriverInfoList");
            }

            bool found = false;
            var chosen = new SP_DRVINFO_DATA();
            chosen.cbSize = (uint)Marshal.SizeOf(typeof(SP_DRVINFO_DATA));
            for (uint i = 0; ; i++) {
                var drv = new SP_DRVINFO_DATA();
                drv.cbSize = (uint)Marshal.SizeOf(typeof(SP_DRVINFO_DATA));
                if (!SetupDiEnumDriverInfo(set, ref did, SPDIT_CLASSDRIVER, i, ref drv)) {
                    break;
                }
                sb.AppendLine(string.Format("  Candidate[{0}]: Desc='{1}' Mfg='{2}' Prov='{3}'", i, drv.Description, drv.MfgName, drv.ProviderName));
                if (drv.Description != null && drv.Description.IndexOf("WinUsb Device", StringComparison.OrdinalIgnoreCase) >= 0) {
                    chosen = drv;
                    found = true;
                }
            }
            if (!found) throw new Exception("WinUsb Device entry not found in " + infPath + "\n" + sb.ToString());

            if (!SetupDiSetSelectedDriver(set, ref did, ref chosen)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiSetSelectedDriver");
            }

            bool needReboot = false;
            if (!DiInstallDevice(IntPtr.Zero, set, ref did, ref chosen, 0, out needReboot)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "DiInstallDevice");
            }
            sb.AppendLine("DiInstallDevice OK, needReboot=" + needReboot);

            // Refresh device class reg key and register DeviceInterfaceGUIDs for libusb discovery
            IntPtr hKey = SetupDiOpenDevRegKey(set, ref did, DICS_FLAG_GLOBAL, 0, DIREG_DEV, KEY_SET_VALUE);
            if (hKey != new IntPtr(-1)) {
                string multi = interfaceGuid + "\0\0";
                byte[] bytes = Encoding.Unicode.GetBytes(multi);
                int rrc = RegSetValueEx(hKey, "DeviceInterfaceGUIDs", 0, REG_MULTI_SZ, bytes, bytes.Length);
                RegCloseKey(hKey);
                sb.AppendLine("Set DeviceInterfaceGUIDs=" + interfaceGuid + " rc=" + rrc);
            } else {
                sb.AppendLine("WARN SetupDiOpenDevRegKey failed err=" + Marshal.GetLastWin32Error());
            }
            return sb.ToString();
        } finally {
            SetupDiDestroyDeviceInfoList(set);
        }
    }
}
'@

Add-Type -TypeDefinition $cs
$guid = '{A5DCBF10-6530-11D2-901F-00C04FB951ED}'
# Use a dedicated interface GUID for libusb WinUSB enumeration
$ifaceGuid = '{C3E4A2F0-8B51-4F9E-9A2D-7B4E10210001}'
$res = [WinUsbBinder]::BindInboxWinUsb($TargetInstanceId, 'C:\Windows\INF\winusb.inf', $ifaceGuid)
Log $res

# Cycle device so WinUSB picks up DeviceInterfaceGUIDs immediately
Log "Restarting device node for GUID pickup..."
& pnputil.exe /restart-device "$TargetInstanceId" | ForEach-Object { Log "pnputil: $_" }
Start-Sleep -Seconds 2
$dev = Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID = '$($TargetInstanceId.Replace('\','\\'))'"
Log ("FINAL: Status=$($dev.Status) Class=$($dev.PNPClass) Service=$($dev.Service) Err=$($dev.ConfigManagerErrorCode) Name=$($dev.Name)")
