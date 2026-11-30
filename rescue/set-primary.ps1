# set-primary.ps1 - make the EXTERNAL monitor the primary display while keeping extend.
# Detects the panels by their current resolution: the external runs 2048x1152 here,
# the internal panel runs 1707x1067. Nothing is disabled; only positions/flags change.
# ASCII only. Self-elevates.
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'set-primary.log'
function Log([string]$m) { Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$PSCommandPath)
    exit 0
}

Add-Type @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
    public int dmFields;
    public int dmPositionX, dmPositionY;
    public int dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels;
    public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
}

[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct DISPLAY_DEVICE {
    public int cb;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
    public int StateFlags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
}

public static class Disp {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplaySettings(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwflags, IntPtr lParam);
}
'@

$DM_POSITION = 0x20
$CDS_UPDATEREGISTRY = 0x1
$CDS_NORESET = 0x10000000
$CDS_SET_PRIMARY = 0x10
$DISP_CHANGE_SUCCESSFUL = 0

function Get-Panels {
    $out = @()
    for ($i = 0; $i -lt 10; $i++) {
        $dd = New-Object DISPLAY_DEVICE
        $dd.cb = [System.Runtime.InteropServices.Marshal]::SizeOf($dd)
        if (-not [Disp]::EnumDisplayDevices([NullString]::Value, [uint32]$i, [ref]$dd, 0)) { break }
        if (($dd.StateFlags -band 0x1) -eq 0) { continue }   # DISPLAY_DEVICE_ACTIVE
        $dm = New-Object DEVMODE
        $dm.dmSize = [short][System.Runtime.InteropServices.Marshal]::SizeOf($dm)
        if (-not [Disp]::EnumDisplaySettings($dd.DeviceName, -1, [ref]$dm)) { continue }  # ENUM_CURRENT_SETTINGS
        $out += [pscustomobject]@{ Name = $dd.DeviceName; W = $dm.dmPelsWidth; H = $dm.dmPelsHeight; X = $dm.dmPositionX; Y = $dm.dmPositionY }
    }
    return $out
}

$panels = @(Get-Panels)
foreach ($p in $panels) { Log ("panel: " + $p.Name + " " + $p.W + "x" + $p.H + " at " + $p.X + "," + $p.Y) }

$ext = $panels | Where-Object { $_.W -eq 2048 } | Select-Object -First 1
if (-not $ext) { $ext = $panels | Sort-Object W -Descending | Select-Object -First 1 }
$int = $panels | Where-Object { $_.Name -ne $ext.Name } | Select-Object -First 1
if (-not $ext) { Log "ABORT: no display found"; exit 1 }
Log ("external (new primary) = " + $ext.Name)
if ($int) { Log ("other = " + $int.Name) }

# put the new primary at 0,0 and flag it as primary
$dm = New-Object DEVMODE
$dm.dmSize = [short][System.Runtime.InteropServices.Marshal]::SizeOf($dm)
[void][Disp]::EnumDisplaySettings($ext.Name, -1, [ref]$dm)
$dm.dmPositionX = 0
$dm.dmPositionY = 0
$dm.dmFields = $dm.dmFields -bor $DM_POSITION
$r1 = [Disp]::ChangeDisplaySettingsEx($ext.Name, [ref]$dm, [IntPtr]::Zero, ($CDS_UPDATEREGISTRY -bor $CDS_NORESET -bor $CDS_SET_PRIMARY), [IntPtr]::Zero)
Log ("set primary rc=" + $r1)

# move the other panel to the right of it
if ($int) {
    $dm2 = New-Object DEVMODE
    $dm2.dmSize = [short][System.Runtime.InteropServices.Marshal]::SizeOf($dm2)
    [void][Disp]::EnumDisplaySettings($int.Name, -1, [ref]$dm2)
    $dm2.dmPositionX = $ext.W
    $dm2.dmPositionY = 0
    $dm2.dmFields = $dm2.dmFields -bor $DM_POSITION
    $r2 = [Disp]::ChangeDisplaySettingsEx($int.Name, [ref]$dm2, [IntPtr]::Zero, ($CDS_UPDATEREGISTRY -bor $CDS_NORESET), [IntPtr]::Zero)
    Log ("move other rc=" + $r2)
}

# commit
$rc = [Disp]::ChangeDisplaySettingsEx([NullString]::Value, [ref]$dm, [IntPtr]::Zero, 0, [IntPtr]::Zero)
Log ("commit rc=" + $rc)

Start-Sleep -Seconds 3
Add-Type -AssemblyName System.Windows.Forms
foreach ($s in [System.Windows.Forms.Screen]::AllScreens) { Log ("screen: " + $s.DeviceName + " " + $s.Bounds.Width + "x" + $s.Bounds.Height + " primary=" + $s.Primary) }
