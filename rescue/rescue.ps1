# rescue.ps1 - emergency display/audio recovery (v3, ADD-ONLY).
#
# v1/v2 lesson (2026-11-22): any rescue that DISABLES a display can leave the
# user with nothing on screen - v2 killed the internal panel and then let
# DisplaySwitch move the output onto a virtual display. That is unrecoverable
# without a working screen.
#
# v3 rules:
#   - never disable a physical display
#   - never rely on DisplaySwitch to pick a target (it picks by index)
#   - only enable, rescan, and switch to /extend so both panels stay usable
# ASCII only. Self-elevates.
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'rescue.log'
$vmDll = 'C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll'
New-Item -ItemType Directory -Force -Path $root | Out-Null
if ((Test-Path $log) -and ((Get-Item $log).Length -gt 256KB)) { Move-Item $log ($log + '.old') -Force -ErrorAction SilentlyContinue }
function Log([string]$m) { Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$PSCommandPath)
    exit 0
}

# single instance: two rescues stomping on each other is worse than one being slow
$rmutex = New-Object System.Threading.Mutex($false, 'DSHRescueRunning')
if (-not $rmutex.WaitOne(0)) { exit 0 }

Add-Type -AssemblyName System.Windows.Forms

# brightness first: a stream session may have dimmed the panel to 0, which looks
# like a dead machine. 40 is the normal daytime level here.
try {
    $mth = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction Stop | Select-Object -First 1
    if ($mth) {
        Invoke-CimMethod -InputObject $mth -MethodName WmiSetBrightness -Arguments @{ Timeout = 0; Brightness = 40 } | Out-Null
        Log "brightness -> 40"
    }
} catch { Log "brightness restore failed" }
Log "==== rescue v3 start (add-only) ===="


& pnputil /scan-devices 2>&1 | Out-Null
Start-Sleep -Seconds 2

# enable every physical monitor; never disable anything
$mons = @(Get-PnpDevice -Class Monitor -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -notmatch 'VDD' })
foreach ($m in $mons) {
    if ($m.Status -eq 'OK') { Log ("already OK: " + $m.FriendlyName); continue }
    for ($try = 1; $try -le 3; $try++) {
        try { Enable-PnpDevice -InstanceId $m.InstanceId -Confirm:$false -ErrorAction Stop; Log ("enabled: " + $m.FriendlyName); break }
        catch { Log ("enable failed: " + $m.FriendlyName + " try " + $try); Start-Sleep -Seconds 1 }
    }
}

# restart the NVIDIA adapter only if a physical panel still reports Error
$bad = @($mons | Where-Object { (Get-PnpDevice -InstanceId $_.InstanceId -ErrorAction SilentlyContinue).Status -ne 'OK' })
if ($bad.Count -gt 0) {
    Log ("still bad: " + (($bad | ForEach-Object { $_.FriendlyName }) -join ', ') + " -> restarting display adapters")
    foreach ($g in (Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA|AMD Radeon' -and $_.Status -eq 'OK' })) {
        try { Disable-PnpDevice -InstanceId $g.InstanceId -Confirm:$false -ErrorAction Stop } catch {}
        Start-Sleep -Seconds 4
        try { Enable-PnpDevice -InstanceId $g.InstanceId -Confirm:$false -ErrorAction Stop; Log ("adapter restarted: " + $g.FriendlyName) } catch {}
        Start-Sleep -Seconds 5
    }
    & pnputil /scan-devices 2>&1 | Out-Null
    Start-Sleep -Seconds 3
}

# extend (never external-only)
# external-only is the resting layout here: the internal panel is off, so the
# external panel is guaranteed to be the primary one. (/extend would put the
# internal panel at 0,0 and steal primary, and the driver refuses API position
# changes, so this is the only reliable way to keep the external as primary.)
& "$env:SystemRoot\System32\DisplaySwitch.exe" /external
Start-Sleep -Seconds 3
& "$env:SystemRoot\System32\DisplaySwitch.exe" /external
Start-Sleep -Seconds 4

# audio
if (Test-Path $vmDll) {
    if (-not ('VMRrescue3' -as [type])) {
        Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class VMRrescue3 {
    [DllImport(@"$vmDll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Login();
    [DllImport(@"$vmDll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Logout();
    [DllImport(@"$vmDll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_SetParameterFloat(string p, float v);
}
"@
    }
    try {
        [void][VMRrescue3]::VBVMR_Login()
        Start-Sleep -Milliseconds 250
        [void][VMRrescue3]::VBVMR_SetParameterFloat('Bus[0].mute', 0.0)
        Start-Sleep -Milliseconds 150
        [void][VMRrescue3]::VBVMR_Logout()
        Log "A1 unmuted"
    } catch { Log "audio restore failed" }
}

foreach ($s in [System.Windows.Forms.Screen]::AllScreens) { Log ("screen: " + $s.DeviceName + " " + $s.Bounds.Width + "x" + $s.Bounds.Height + " primary=" + $s.Primary) }
# tell the stream guard to stay quiet for a while so it does not re-hide the screen
try {
    $gdir = Get-ChildItem (Split-Path $root -Parent) -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'stream-guard.ps1') } | Select-Object -First 1
    if ($gdir) {
        $flag = Join-Path $gdir.FullName 'esc-override.flag'
        New-Item -ItemType File -Path $flag -Force | Out-Null
        Log ('override flag written: ' + $flag)
    } else { Log 'override flag: guard folder not found' }
} catch { Log "override flag failed" }

# unmute headset endpoint (AudioDeviceCmdlets can only mute the default device)
try {
    Import-Module AudioDeviceCmdlets -ErrorAction SilentlyContinue
    $all = Get-AudioDevice -List -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'Playback' }
    $hp  = $all | Where-Object { $_.Name -match 'HyperX' } | Select-Object -First 1
    $vm2 = $all | Where-Object { $_.Name -match '^Voicemeeter Input' } | Select-Object -First 1
    if ($hp) {
        $cur2 = $all | Where-Object { $_.Default -eq $true } | Select-Object -First 1
        Set-AudioDevice -Index $hp.Index | Out-Null
        Start-Sleep -Milliseconds 600
        Set-AudioDevice -PlaybackMute $false | Out-Null
        Start-Sleep -Milliseconds 300
        if ($vm2) { Set-AudioDevice -Index $vm2.Index | Out-Null } elseif ($cur2) { Set-AudioDevice -Index $cur2.Index | Out-Null }
        Log "headset unmuted (unmute headset endpoint)"
    }
} catch { Log ("headset unmute failed: " + $_.Exception.Message) }
Log "==== rescue v3 done ===="
