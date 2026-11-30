# wallpaper-boot-guard.ps1 -- ASCII ONLY
#
# EMERGENCY ESCAPE HATCH for wallpaper-boot.ps1.
#
# WHY THIS IS A SEPARATE PROCESS
#   wallpaper-boot.ps1 hides the whole shell (desktop icons + taskbars) and
#   drops an opaque black curtain over every monitor.  If that process ever
#   WEDGES -- stuck inside a blocking Win32 call, a hung screen capture, a
#   deadlock -- its own catch/finally never runs, and the machine is left with
#   a black screen and an invisible desktop.  An escape key polled INSIDE that
#   process cannot help, because the process is not running any of our code.
#
#   So the escape key is polled here, in a second process that shares nothing
#   with the first one.  This process only ever does short, non-blocking work,
#   so it cannot wedge the same way.
#
# WHAT ESC DOES
#   Gives the main script up to $GraceMs to unwind by itself (its finally does
#   the clean thing: close the curtain, close the pop-out, restore the shell).
#   If it is still alive after that, it gets killed, and we restore the desktop
#   ourselves.  Either way the shell ends up visible again.
#
# IT IS ALSO A CRASH NET
#   The main script can crash hard (no finally).  We notice its process is gone
#   and restore the desktop anyway.  All the restore calls are idempotent --
#   on a normal exit they find nothing left to undo and do nothing.
#
# USAGE (the main script starts it; you never run it by hand)
#   powershell -File wallpaper-boot-guard.ps1 -MainPid 1234 -WindowName BootIntro
#
# TO UNDO A STUCK SCRIPT BY HAND: run the restore .bat that sits next to this
# file in D:\cherry\ai\bin\ (its name is Chinese -- that is fine, FILE NAMES may
# be Chinese; it is the file CONTENT that must stay ASCII)

param(
    [Parameter(Mandatory = $true)][int]$MainPid,
    [string]$WindowName = 'BootIntro',
    [int]$MaxSeconds   = 180,     # hard cap; a normal run finishes in ~11s
    [int]$GraceMs      = 1200     # let the main script's own finally run first
)

$ErrorActionPreference = 'SilentlyContinue'

$LogFile = Join-Path $PSScriptRoot 'wallpaper-boot-guard.log'
function Write-GLog {
    param([string]$Msg)
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Msg
    Add-Content -Path $LogFile -Value $line -Encoding ASCII
}

if (-not ('GB' -as [type])) {
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;

public class GB {
    public delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string name);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowExW(IntPtr p, IntPtr c, string cls, string n);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);

    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW", SetLastError=true)]
    public static extern IntPtr GetWindowLongPtr(IntPtr h, int i);
    [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW", SetLastError=true)]
    public static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);

    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool SetLayeredWindowAttributes(IntPtr h, uint key, byte alpha, uint flags);
    [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool erase);
    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);

    public static string Cls(IntPtr h) {
        var sb = new StringBuilder(256);
        GetClassName(h, sb, 256);
        return sb.ToString();
    }

    public static string Title(IntPtr h) {
        var sb = new StringBuilder(512);
        GetWindowTextW(h, sb, 512);
        return sb.ToString();
    }
}
"@
}

# !!! Same trap as the main script: PowerShell's $null does NOT marshal to a
# NULL pointer for P/Invoke string params.  Always pass [NullString]::Value.
$N = [NullString]::Value

$GWL_EXSTYLE   = -20
$WS_EX_LAYERED = 0x00080000
$LWA_ALPHA     = 0x00000002
$VK_ESCAPE     = 0x1B
$WM_CLOSE      = 0x0010

# Remove the WS_EX_LAYERED style AND force alpha to 255.
#
# 2026-10-03: leaving WS_EX_LAYERED on a window makes it render DARKER even at
# alpha 255.  The whole desktop went from luminance 80 to 35 that way.  So the
# style has to come off, not just the alpha.
function Invoke-Unlayer {
    param([IntPtr]$H)
    if ($H -eq [IntPtr]::Zero) { return }
    $ex = [GB]::GetWindowLongPtr($H, $GWL_EXSTYLE)
    if (([int64]$ex -band $WS_EX_LAYERED) -ne 0) {
        [void][GB]::SetLayeredWindowAttributes($H, 0, 255, $LWA_ALPHA)
        [void][GB]::SetWindowLongPtr($H, $GWL_EXSTYLE, [IntPtr]([int64]$ex -band (-bnot $WS_EX_LAYERED)))
        [void][GB]::InvalidateRect($H, [IntPtr]::Zero, $true)
        Write-GLog ("  un-layered hwnd " + $H)
    }
}

# Find the desktop icon list view the same way the main script does: walk the
# top-level window list for Progman / WorkerW, then descend.
function Get-IconWnd {
    $tops = New-Object System.Collections.ArrayList
    $cb = [GB+EnumProc]{
        param($h, $l)
        $c = [GB]::Cls($h)
        if ($c -eq 'Progman' -or $c -eq 'WorkerW') { [void]$tops.Add($h) }
        return $true
    }
    [void][GB]::EnumWindows($cb, [IntPtr]::Zero)
    foreach ($t in $tops) {
        $dv = [GB]::FindWindowExW($t, [IntPtr]::Zero, 'SHELLDLL_DefView', $N)
        if ($dv -eq [IntPtr]::Zero) { continue }
        $lv = [GB]::FindWindowExW($dv, [IntPtr]::Zero, 'SysListView32', $N)
        if ($lv -ne [IntPtr]::Zero) { return $lv }
    }
    return [IntPtr]::Zero
}

# Put every window the main script may have hidden back to normal.
function Restore-Desktop {
    Invoke-Unlayer (Get-IconWnd)
    Invoke-Unlayer ([GB]::FindWindowW('Shell_TrayWnd', $N))
    $s = [IntPtr]::Zero
    for ($i = 0; $i -lt 8; $i++) {
        $s = [GB]::FindWindowExW([IntPtr]::Zero, $s, 'Shell_SecondaryTrayWnd', $N)
        if ($s -eq [IntPtr]::Zero) { break }
        Invoke-Unlayer $s
    }
}

function Test-MainAlive {
    return [bool](Get-Process -Id $MainPid -ErrorAction SilentlyContinue)
}

# ------------------------------------------------------------------ main ----

Write-GLog ("=== guard up (main pid {0}, window '{1}') ===" -f $MainPid, $WindowName)

$sw       = [Diagnostics.Stopwatch]::StartNew()
$escSeen  = $false
$timedOut = $false

if ($MainPid -le 0 -or $MainPid -eq $PID) {
    Write-GLog "guard: bad -MainPid -- nothing to watch"
}
elseif (-not (Test-MainAlive)) {
    # !!! The main script is ALREADY GONE.  DO NOT just exit. !!!
    # PowerShell takes a beat to start, so it is entirely normal for this process
    # to be scheduled only AFTER the main script has already finished -- or been
    # killed.  The two look identical from here:
    #   a) it finished normally   -> restoring is a harmless no-op
    #   b) it was killed / crashed and its finally never ran
    #                             -> WE are the only thing left that can put
    #                                the desktop back
    # Always restore.  Caught live on 2026-10-07: a hard-killed run left the
    # icons and taskbar layered with alpha 0, and this branch simply exited.
    Write-GLog "guard: main process was already gone when we started -- restoring just in case"
}
else {
    while ($true) {
        if (([GB]::GetAsyncKeyState($VK_ESCAPE) -band 0x8000) -ne 0) { $escSeen = $true; break }
        if (-not (Test-MainAlive)) { break }
        if ($sw.ElapsedMilliseconds -gt ($MaxSeconds * 1000)) { $timedOut = $true; break }
        Start-Sleep -Milliseconds 60
    }

    if ($escSeen) {
        Write-GLog ("ESC at {0}ms -- giving the main script {1}ms to unwind on its own" -f $sw.ElapsedMilliseconds, $GraceMs)
        $gw = [Diagnostics.Stopwatch]::StartNew()
        while ($gw.ElapsedMilliseconds -lt $GraceMs) {
            if (-not (Test-MainAlive)) { break }
            Start-Sleep -Milliseconds 100
        }
        if (Test-MainAlive) {
            Write-GLog "main script did not exit in time -- killing it"
            Stop-Process -Id $MainPid -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 250
        } else {
            Write-GLog "main script exited on its own -- just making sure"
        }
    } elseif ($timedOut) {
        Write-GLog ("guard: {0}s cap reached -- the main script is wedged, killing it" -f $MaxSeconds)
        Stop-Process -Id $MainPid -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 250
    } else {
        Write-GLog ("main script exited normally at {0}ms" -f $sw.ElapsedMilliseconds)
    }
}

# Always finish by restoring, whatever brought us here.  Every call is a no-op
# when there is nothing to undo, so this is safe on the normal path too.
Restore-Desktop

# Close EVERY intro pop-out, not just the first: the main script now opens one
# per monitor (BootIntro, BootIntro2, ...).  FindWindowW only ever returns the
# first match, so walk the top-level window list by title prefix instead.
$boots = New-Object System.Collections.ArrayList
$cb = [GB+EnumProc]{
    param($h, $l)
    if (-not [GB]::IsWindowVisible($h)) { return $true }
    $t = [GB]::Title($h)
    if ($t -and $t.StartsWith($WindowName)) { [void]$boots.Add($h) }
    return $true
}
[void][GB]::EnumWindows($cb, [IntPtr]::Zero)
foreach ($h in $boots) {
    [void][GB]::PostMessage($h, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)
    Write-GLog ("  closed pop-out hwnd " + $h)
}
if ($boots.Count -eq 0) { Write-GLog "  no pop-outs left behind" }

Write-GLog "=== guard done (desktop restored) ==="
