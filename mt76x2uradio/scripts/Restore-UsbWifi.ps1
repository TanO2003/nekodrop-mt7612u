# Select Windows' saved WLAN driver for one MT7612U instance.
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$InstanceId,
    [Parameter(Mandatory)][string]$VendorInf,
    [switch]$Restore
)
$ErrorActionPreference = 'Stop'
$hardwareId = 'USB\VID_0E8D&PID_7612'
if ($InstanceId -notmatch '^USB\\VID_0E8D&PID_7612\\[^\\]+$') {
    throw 'Specify the instance ID of this MT7612U USB device.'
}
$present = @(Get-PnpDevice -PresentOnly | Where-Object InstanceId -eq $InstanceId)
if ($present.Count -ne 1) { throw 'The specified USB device is not present.' }
$ids = (Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName DEVPKEY_Device_HardwareIds).Data
if ($ids -notcontains $hardwareId) { throw 'The specified device does not report the MT7612U hardware ID.' }
$serviceKey = 'DEVPKEY_Device_Service'
$bound = (Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName $serviceKey).Data
if ($bound -notin 'WinUSB', 'netr28ux') { throw "Unexpected service on this device: $bound" }

$inf = (Get-Item -LiteralPath $VendorInf).FullName
$store = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
$pattern = '^' + [regex]::Escape($store) + '\\netr28ux\.inf_amd64_[0-9a-f]+\\netr28ux\.inf$'
if ($inf -notmatch $pattern) { throw 'Pass the saved amd64 netr28ux.inf from Windows DriverStore.' }

if (-not ('NekoDrop.UsbWifiDriver' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace NekoDrop {
    public static class UsbWifiDriver {
        const uint CompatibleDriver = 2;

        [StructLayout(LayoutKind.Sequential)]
        struct DeviceInfo {
            public uint Size;
            public Guid ClassGuid;
            public uint DevInst;
            public UIntPtr Reserved;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct InstallParams {
            public uint Size, Flags, FlagsEx;
            public IntPtr Parent, Callback, Context, FileQueue;
            public UIntPtr ClassInstallReserved;
            public uint Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string DriverPath;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct DriverInfo {
            public uint Size, DriverType;
            public UIntPtr Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string Description;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string Manufacturer;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string Provider;
            public System.Runtime.InteropServices.ComTypes.FILETIME Date;
            public ulong Version;
        }

        [DllImport("setupapi.dll", SetLastError = true)]
        static extern IntPtr SetupDiCreateDeviceInfoList(IntPtr classGuid, IntPtr parent);
        [DllImport("setupapi.dll", SetLastError = true)]
        static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiOpenDeviceInfo(IntPtr set, string id, IntPtr parent, uint flags, ref DeviceInfo device);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiGetDeviceInstallParams(IntPtr set, ref DeviceInfo device, ref InstallParams settings);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiSetDeviceInstallParams(IntPtr set, ref DeviceInfo device, ref InstallParams settings);
        [DllImport("setupapi.dll", SetLastError = true)]
        static extern bool SetupDiBuildDriverInfoList(IntPtr set, ref DeviceInfo device, uint listType);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiEnumDriverInfo(IntPtr set, ref DeviceInfo device, uint listType, uint index, ref DriverInfo driver);
        [DllImport("newdev.dll", SetLastError = true)]
        static extern bool DiInstallDevice(IntPtr parent, IntPtr set, ref DeviceInfo device,
            ref DriverInfo driver, uint flags, out bool reboot);

        static void Check(bool success, string operation) {
            if (success) return;
            int error = Marshal.GetLastWin32Error();
            throw new Win32Exception(error, operation + ": " + new Win32Exception(error).Message);
        }

        public static string Select(string instance, string inf, bool install, out bool reboot) {
            reboot = false;
            IntPtr set = SetupDiCreateDeviceInfoList(IntPtr.Zero, IntPtr.Zero);
            Check(set != new IntPtr(-1), "Create device list");
            try {
                var device = new DeviceInfo { Size = (uint)Marshal.SizeOf(typeof(DeviceInfo)) };
                Check(SetupDiOpenDeviceInfo(set, instance, IntPtr.Zero, 0, ref device), "Open MT7612U instance");
                var settings = new InstallParams { Size = (uint)Marshal.SizeOf(typeof(InstallParams)) };
                Check(SetupDiGetDeviceInstallParams(set, ref device, ref settings), "Read install parameters");
                settings.Flags |= 0x10000; // DI_ENUMSINGLEINF
                settings.FlagsEx |= 0x800; // DI_FLAGSEX_ALLOWEXCLUDEDDRVS
                settings.DriverPath = inf;
                Check(SetupDiSetDeviceInstallParams(set, ref device, ref settings), "Scope list to the saved INF");
                Check(SetupDiBuildDriverInfoList(set, ref device, CompatibleDriver), "Find compatible driver");
                var driver = new DriverInfo { Size = (uint)Marshal.SizeOf(typeof(DriverInfo)) };
                Check(SetupDiEnumDriverInfo(set, ref device, CompatibleDriver, 0, ref driver), "Select WLAN driver");
                if (install) {
                    // DIIDFLAG_NOFINISHINSTALLUI. The caller reports reboot status.
                    Check(DiInstallDevice(IntPtr.Zero, set, ref device, ref driver, 2, out reboot),
                        "Install the selected driver on the USB instance");
                }
                return driver.Description + " (" + driver.Provider + ")";
            } finally {
                SetupDiDestroyDeviceInfoList(set);
            }
        }
    }
}
'@
}

$reboot = $false
$choice = [NekoDrop.UsbWifiDriver]::Select($InstanceId, $inf, $false, [ref]$reboot)
Write-Host "USB instance: $InstanceId"
Write-Host "Current service: $bound. Available WLAN driver: $choice"
if (-not $Restore) { return }
if ($bound -eq 'netr28ux') { Write-Host 'The WLAN driver is already bound.'; return }
if (-not $PSCmdlet.ShouldProcess($InstanceId, "Bind $choice from $inf")) { return }
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Start an elevated PowerShell to restore the driver.'
}
if ((Get-Process 'nekodrop-radio-mt76x2u' -ErrorAction SilentlyContinue) -or
    ([IO.Directory]::GetFiles('\\.\pipe\') -contains '\\.\pipe\winawdl-radio')) {
    throw 'Stop the AirDrop chain before restoring its USB driver.'
}
if ((Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName $serviceKey).Data -ne $bound) {
    throw 'The USB binding changed since preflight. Review it again.'
}
$null = [NekoDrop.UsbWifiDriver]::Select($InstanceId, $inf, $true, [ref]$reboot)
if ($reboot) {
    throw 'Windows reports a reboot is needed to complete this USB driver change.'
}
for ($attempt = 0; $attempt -lt 15; $attempt++) {
    $device = Get-PnpDevice -InstanceId $InstanceId -ErrorAction SilentlyContinue
    $service = (Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName $serviceKey -ErrorAction SilentlyContinue).Data
    if ($device.Status -eq 'OK' -and $device.Class -eq 'Net' -and $service -eq 'netr28ux') {
        Write-Host "Windows WLAN driver restored for $InstanceId."
        return
    }
    Start-Sleep -Seconds 1
}
throw 'Driver selection completed, but Windows did not confirm a healthy USB network adapter.'
