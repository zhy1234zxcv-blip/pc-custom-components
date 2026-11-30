# =============================================================================
#  wallpaper-boot.ps1  --  boot intro animation orchestrator
#
#  ASCII ONLY.  PS 5.1 reads a .ps1 without a BOM as GBK, so non-ASCII bytes
#  corrupt the parser.  Keep this file pure ASCII.  (Chinese notes live in the
#  companion markdown / INVENTORY.md instead.)
#
#  WHAT IT DOES
#    1. drop an opaque black curtain on EVERY monitor, before anything else
#       (one window per monitor -- see New-Curtain)
#    2. hide the Windows shell (desktop icons + taskbar) by making it fully
#       transparent -- it stays interactive, just invisible
#    3. wait for the user to finish signing in, PROVE the screen is black, then
#       play the intro video on every active monitor
#    4. after the intro has actually finished, close the pop-outs, fade the
#       curtain out and fade the shell back in
#
#  MULTI-MONITOR
#    Works with no external screen, with the external screen as the only screen,
#    and with both screens in extend mode.  Geometry is re-read LIVE on every
#    loop turn (GetSystemMetrics + EnumDisplayMonitors).  Do NOT use
#    System.Windows.Forms.Screen / SystemInformation.VirtualScreen for this:
#    both CACHE the monitor list on first use, so a display change during logon
#    leaves them stale for the rest of the process -- that is how the curtain
#    ended up 2800x1260 on a 2560x1440 screen (2026-11-21) and why the desktop
#    showed around it.
#
#  WHY NOT hideDesktopIcons
#    Wallpaper Engine's own "-control hideDesktopIcons" can only toggle, with no
#    transition.  Attaching WS_EX_LAYERED to the shell windows and driving
#    SetLayeredWindowAttributes gives a real fade.  Verified working on this
#    machine 2026-10-03 (Win11 25H2 / 26200.9445).
#
#  WINDOWS TOUCHED
#    desktop icons : Progman > SHELLDLL_DefView > SysListView32   (child window)
#    taskbar       : Shell_TrayWnd                                 (top-level)
#    secondary mon : Shell_SecondaryTrayWnd                        (one per extra monitor)
#
#  SAFETY
#    Everything is restored in a finally block.  If the script is killed hard,
#    run wallpaper-boot-restore.bat, or just restart explorer.exe.
# =============================================================================

[CmdletBinding()]
param(
    # intro animation (mp4). Plays once on the main monitor.
    # boot_intro.mp4 = the 550W clip, 6s of content + a 4s pure-black tail
    # (built with ffmpeg tpad).  The black tail is deliberate: Wallpaper Engine
    # loops video wallpapers, and the "openWallpaper" subprocess costs ~1.1s,
    # so the real on-screen time is always a bit longer than $IntroMs.  The
    # pad absorbs that slack -- if we are late, the viewer just sees black
    # instead of the logo restarting.
    # Speed variants (all 2560x1600, all ending on several seconds of pure black):
    #   boot_intro.mp4      1x   -- 6.0s of content (3.5s of it a static hold)  <- default
    #   boot_intro_12x.mp4  1.2x -- 5.0s of content
    #   boot_intro_15x.mp4  1.5x -- 4.0s of content
    #   boot_intro_2x.mp4   2x   -- 3.0s of content
    # boot_intro_nolead.mp4 == boot_intro.mp4 with the first 0.75s cut off.
    # That leading 0.75s is pure black, and our curtain is black too, so it was
    # 0.75s of duplicate black before the logo faded in.  Measured 2026-10-07:
    # the first frame bright enough to register moved from 1.00s to 0.20s.
    #
    # !!! EMPTY BY DEFAULT, RESOLVED IN THE BODY !!!
    # $PSScriptRoot does NOT exist inside param(): it comes back as an empty
    # string, Join-Path throws "Cannot bind argument to parameter 'Path'
    # because it is an empty string", and the whole script dies before it can
    # write a single log line.  That is exactly what happened after the move
    # from D:\cherry\ai\bin to the "custom components" folder on D: (2026-11-21):
    # the WallpaperBootIntro task fired, wscript returned 0, and nothing ran.
    [string]$Intro     = '',

    # Name of the pop-out window the intro plays in.  The desktop wallpaper is
    # never touched, so there is nothing to "switch back" to.
    [string]$WindowName = 'BootIntro',

    # Which monitors the intro plays on:
    #   -1  = EVERY active monitor (default).  A boot animation that only plays
    #         on the laptop panel is invisible when the lid is shut and the
    #         external screen is the only one in use, and it is the wrong screen
    #         when the TV is the one being looked at.  One pop-out per monitor,
    #         all started together, so whichever screen the user looks at shows
    #         the animation.
    #  >=0  = only that index into the live monitor list (debug / single-screen
    #         testing).  Out of range falls back to every monitor.
    # Whatever is chosen, the black curtain covers ALL monitors.
    [int]$Monitor      = -1,

    # How long the intro stays on screen before we switch away (ms).
    #
    # !!! LEGACY / OVERRIDE ONLY !!!
    # The normal timing is derived from the clip itself, because a fixed
    # "IntroMs since the openWallpaper request" cannot know how long Wallpaper
    # Engine took to start decoding -- on a cold logon that is 0.8-1.5s, and the
    # animation then got cut before it finished.  Default behaviour now:
    #   hold = IntroContentMs - FirstFrameMs, measured from the moment the first
    #   bright frame is actually confirmed on screen.
    # Pass -IntroMs explicitly to force the old request-relative timing.
    [int]$IntroMs      = -1,

    # The intro clip's CONTENT length (ms).  boot_intro_nolead.mp4 is 10s long:
    # 6.0s of content + a 4.0s pure-black tail that absorbs Wallpaper Engine's
    # loop point.  See the file list above.
    [int]$IntroContentMs = 6000,

    # When the first bright frame appears in the clip (ms).  Measured 2026-10-07
    # on boot_intro_nolead.mp4: 0.20s.  Used to turn "first frame confirmed"
    # into "clip time now", so the full content can be played out.
    [int]$FirstFrameMs   = 200,

    # Curtain coverage threshold.  A monitor whose brightest sampled pixel is
    # above this is considered NOT covered by the black curtain (measured:
    # curtain 0-6, desktop 255).  See Test-CurtainCover.
    [int]$CoverMax       = 24,

    # Curtain fade-out duration (ms).
    #
    # The intro is a small logo on a large black field (luminance ~0) and the
    # desktop wallpaper is a full bright image, so crossing that gap too fast
    # reads as a flash rather than a dissolve.  1500ms was too abrupt, 3000ms
    # felt sluggish -- the user picked 1000ms after trying the range.  Honoured
    # exactly now that the loop is time-based.
    [int]$FadeMs       = 1000,

    # wpe exe
    [string]$WpeExe    = 'E:\steam\steamapps\common\wallpaper_engine\wallpaper64.exe',

    # diagnostics
    [switch]$SkipIntro,        # do not touch the wallpaper, only hide/fade shell
    [switch]$NoFade,           # hide instantly, show instantly
    [switch]$RestoreOnly,      # just put the shell back and exit
    [switch]$NoDiagShot        # skip the mid-intro evidence screenshot
)

$ErrorActionPreference = 'Stop'

# ---- path defaults (resolved HERE, not in param(): see the $Intro note) -----
# $PSScriptRoot is only valid in the script body in PS 5.1.
$script:Here = $PSScriptRoot
if (-not $Intro) { $Intro = Join-Path $PSScriptRoot 'wallpaper\boot_intro_nolead.mp4' }
if (-not $script:DiagDir) { $script:DiagDir = Join-Path $PSScriptRoot 'diag' }
$script:GuardPath = Join-Path $PSScriptRoot 'wallpaper-boot-guard.ps1'

# Pop-out windows opened this run (one per monitor).  Declared here so the
# finally block can always close whatever was opened, even on an early throw.
$script:PopupNames = @()

# !!! time the module-level setup, which happens BEFORE the first log line !!!
# Everything up here is on the boot-flash critical path but was invisible: the
# first "=== wallpaper-boot start ===" line is written after this section, so
# the log could never say how long it took.  Measured 2026-10-08: the gap from
# the start line to the first curtain sub-timing was ~936ms, which is roughly
# this.  The C# in the Add-Type below is COMPILED AT RUNTIME, which is the
# prime suspect.
$script:SwInit = [Diagnostics.Stopwatch]::StartNew()

# ---------------------------------------------------------------- interop ----
# Add-Type COMPILES the C# below with csc at runtime.  Measured on this machine
# 2026-10-08 and 2026-10-21: 0.6s warm, 3-12s under boot-time CPU/disk load --
# and every one of those seconds is a second the DESKTOP is visible before the
# curtain exists.  So the same source is also shipped precompiled as
# wb-interop.dll next to this script; loading an assembly takes ~10ms.  If the
# DLL is missing/corrupt we fall straight back to compiling it.
$WbDll = Join-Path $PSScriptRoot 'wb-interop.dll'
if (-not ('WB' -as [type]) -and (Test-Path $WbDll)) {
    try { [void][System.Reflection.Assembly]::LoadFrom($WbDll) } catch { }
}
if (-not ('WB' -as [type])) {
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;

public class WB {
    public delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr FindWindow(IntPtr cls, IntPtr name);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string name);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowExW(IntPtr p, IntPtr c, string cls, string n);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);

    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW", SetLastError=true)]
    public static extern IntPtr GetWindowLongPtr(IntPtr h, int i);
    [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW", SetLastError=true)]
    public static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);

    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool SetLayeredWindowAttributes(IntPtr h, uint key, byte alpha, uint flags);
    [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool erase);

    // Used to close the Wallpaper Engine pop-out window when the intro ends.
    // We -control removeWallpaper does NOT close it (tested 2026-10-03), so we
    // post WM_CLOSE straight to the window instead.  That works.
    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);

    // Global key state, so the "skip the intro" hotkey works without focus.
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);

    // Used to lift the Wallpaper Engine pop-out above our own curtain.
    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);

    // Per-monitor DPI awareness.  MUST be called before anything reads screen
    // bounds.  Without this the process is DPI-virtualised and reports LOGICAL
    // pixels (2048x1152 here) while Wallpaper Engine wants PHYSICAL ones
    // (2560x1440) -- the pop-out then covers only ~64% of the screen with
    // desktop showing around it.
    [DllImport("user32.dll")] public static extern IntPtr SetProcessDpiAwarenessContext(IntPtr ctx);

    // !!! LIVE SCREEN GEOMETRY -- DO NOT USE System.Windows.Forms FOR THIS !!!
    //
    // SystemInformation.VirtualScreen and Screen.AllScreens are CACHED by
    // WinForms on first access: whatever the display topology was when the
    // process first asked is what they keep returning.  At logon the topology
    // is still settling (per-user display config is applied after the PIN, the
    // external screen / spacedesk surface may appear late), and the log has a
    // curtain built at 2800x1260 on a 2560x1440 screen (2026-11-21 15:19) --
    // i.e. the black curtain, and the pop-out after it, were sized for a screen
    // state that no longer existed.  That is the "black screen does not cover"
    // bug.  GetSystemMetrics / EnumDisplayMonitors read the live values.
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    public delegate bool MonProc(IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data);

    [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonProc cb, IntPtr data);

    // !!! WALLPAPER ENGINE AND NON-ASCII PATHS !!!
    // wallpaper64.exe -control openWallpaper -file <path> silently fails to
    // open a file whose path contains non-ASCII characters: it still creates
    // the pop-out window at the requested position, but never puts a frame in
    // it (verified 2026-11-23: same clip, same window size -- ASCII path
    // renders, path under the Chinese-named folder stays black forever).
    // That is why the animation looked "not played" after the component was
    // moved out of D:\cherry\ai\wallpaper (ASCII) into a folder whose name is
    // written in Chinese.
    // The 8.3 short name is ASCII and works; Resolve-WpeMediaPath() uses it and
    // falls back to a copy under %LOCALAPPDATA%.
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    public static extern int GetShortPathNameW(string path, StringBuilder outPath, int size);

    public static string ShortPath(string p) {
        if (String.IsNullOrEmpty(p)) return null;
        var sb = new StringBuilder(1024);
        int n = GetShortPathNameW(p, sb, sb.Capacity);
        if (n <= 0 || n >= sb.Capacity) return null;
        return sb.ToString();
    }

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

    // SM_XVIRTUALSCREEN=76, SM_YVIRTUALSCREEN=77,
    // SM_CXVIRTUALSCREEN=78, SM_CYVIRTUALSCREEN=79
    public static int[] VirtualRect() {
        return new int[] {
            GetSystemMetrics(76), GetSystemMetrics(77),
            GetSystemMetrics(78), GetSystemMetrics(79)
        };
    }

    // Flat quads: x0,y0,w0,h0, x1,y1,w1,h1, ...
    public static int[] MonitorRects() {
        var list = new System.Collections.Generic.List<int>();
        MonProc cb = delegate(IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr d) {
            list.Add(r.Left); list.Add(r.Top);
            list.Add(r.Right - r.Left); list.Add(r.Bottom - r.Top);
            return true;
        };
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero);
        return list.ToArray();
    }
}
"@
}
# how long the runtime C# compile above cost (see $script:SwInit at the top)
$script:MsAddType = $script:SwInit.ElapsedMilliseconds

# Make this process per-monitor DPI aware BEFORE anything reads screen bounds.
# PER_MONITOR_AWARE_V2 = -4.  Returns 0 if it was already set by something else,
# which is fine.  See the note on SetProcessDpiAwarenessContext above.
Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
[void][WB]::SetProcessDpiAwarenessContext([IntPtr](-4))

# Stamped, not logged: Write-Log is not defined until further down, so the
# main flow prints these later.  See $script:SwInit at the top.
$script:MsDpi = $script:SwInit.ElapsedMilliseconds

$GWL_EXSTYLE   = -20
$WS_EX_LAYERED = 0x00080000
$LWA_ALPHA     = 0x00000002

# !!! TRAP !!!
# PowerShell's $null does NOT marshal to a NULL pointer for P/Invoke string
# params -- it becomes an empty string, so FindWindow/FindWindowEx go looking
# for a window whose TITLE is empty and silently return 0.  No error, no
# exception, just a lookup that always fails.
# Always pass [NullString]::Value for "any" / optional string parameters.
# (Documented 2026-10-03, then re-introduced in this very file the same hour.
#  The failure mode is "desktop icon window never appeared".)
$N = [NullString]::Value

# ------------------------------------------------------------- discovery ----

function Get-DesktopIconWnd {
    $tops = New-Object System.Collections.ArrayList
    $cb = [WB+EnumProc]{
        param($h, $l)
        $c = [WB]::Cls($h)
        if ($c -eq 'Progman' -or $c -eq 'WorkerW') { [void]$tops.Add($h) }
        return $true
    }
    [void][WB]::EnumWindows($cb, [IntPtr]::Zero)

    foreach ($t in $tops) {
        $dv = [WB]::FindWindowExW($t, [IntPtr]::Zero, 'SHELLDLL_DefView', $N)
        if ($dv -eq [IntPtr]::Zero) { continue }
        $lv = [WB]::FindWindowExW($dv, [IntPtr]::Zero, 'SysListView32', $N)
        if ($lv -ne [IntPtr]::Zero) { return $lv }
    }
    return [IntPtr]::Zero
}

function Get-ShellTargets {
    $out = New-Object System.Collections.ArrayList

    $icons = Get-DesktopIconWnd
    if ($icons -ne [IntPtr]::Zero) {
        [void]$out.Add([pscustomobject]@{ Name='desktop-icons'; Hwnd=$icons })
    }

    $bar = [WB]::FindWindowW('Shell_TrayWnd', $N)
    if ($bar -ne [IntPtr]::Zero) {
        [void]$out.Add([pscustomobject]@{ Name='taskbar'; Hwnd=$bar })
    }

    # extra monitors each get their own taskbar window
    $sec = [WB]::FindWindowExW([IntPtr]::Zero, [IntPtr]::Zero, 'Shell_SecondaryTrayWnd', $N)
    $i = 0
    while ($sec -ne [IntPtr]::Zero -and $i -lt 8) {
        [void]$out.Add([pscustomobject]@{ Name=("taskbar-mon$($i+1)"); Hwnd=$sec })
        $sec = [WB]::FindWindowExW([IntPtr]::Zero, $sec, 'Shell_SecondaryTrayWnd', $N)
        $i++
    }
    return $out
}

# --------------------------------------------------------------- alpha ------

function Set-ShellAlpha {
    param([int]$Alpha, [switch]$Detach)

    foreach ($t in (Get-ShellTargets)) {
        $ex = [WB]::GetWindowLongPtr($t.Hwnd, $GWL_EXSTYLE)
        $layered = (([int64]$ex -band $WS_EX_LAYERED) -ne 0)

        if ($Alpha -lt 255 -and -not $layered) {
            [void][WB]::SetWindowLongPtr($t.Hwnd, $GWL_EXSTYLE, [IntPtr]([int64]$ex -bor $WS_EX_LAYERED))
        } elseif ($Alpha -ge 255 -and $layered -and $Detach) {
            [void][WB]::SetLayeredWindowAttributes($t.Hwnd, 0, [byte]255, $LWA_ALPHA)
            [void][WB]::SetWindowLongPtr($t.Hwnd, $GWL_EXSTYLE, [IntPtr]([int64]$ex -band (-bnot $WS_EX_LAYERED)))
            [void][WB]::InvalidateRect($t.Hwnd, [IntPtr]::Zero, $true)
            continue
        }

        [void][WB]::SetLayeredWindowAttributes($t.Hwnd, 0, [byte]$Alpha, $LWA_ALPHA)
    }
    # No return value on purpose: PowerShell leaks uncaptured function output
    # into the pipeline, and this function has eleven call sites.
}

function Fade-ShellIn {
    param([int]$Ms = 1500)
    if ($Ms -le 0) { Set-ShellAlpha -Alpha 255 -Detach; return }
    $steps = 30
    for ($i = 1; $i -le $steps; $i++) {
        Test-Abort
        $a = [int](255 * $i / $steps)
        Set-ShellAlpha -Alpha $a
        Start-Sleep -Milliseconds ([int]($Ms / $steps))
    }
    Set-ShellAlpha -Alpha 255 -Detach
}

# --------------------------------------------------------------- helpers ----

# ESC anywhere = "give me my desktop back, now".
#
# Throwing unwinds to the catch/finally in the main block, which closes the
# curtain, closes the pop-out and puts the shell back -- the same end state as
# a normal run, just without the fade.  That is deliberate: one keypress takes
# you from anywhere in the sequence straight to a working desktop.
#
# This covers a SLOW step (a long wait loop).  It cannot cover a STEP THAT
# NEVER RETURNS -- if this process is wedged inside a blocking Win32 call it is
# not running any of our code, so no in-process poll can fire.  That case is
# covered by wallpaper-boot-guard.ps1, a second process with its own ESC poll
# that kills this one and restores the desktop itself.
function Test-Abort {
    if (([WB]::GetAsyncKeyState(0x1B) -band 0x8000) -ne 0) {
        throw [System.OperationCanceledException]::new('ESC pressed')
    }
}

function Wait-ForDesktop {
    param([int]$TimeoutMs = 30000)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        Test-Abort                  # ESC must work from the very first moment
        if ((Get-DesktopIconWnd) -ne [IntPtr]::Zero) { return $true }
        [void](Hide-BlackShark)     # start suppressing it as early as possible
        [void](Sync-Curtains -ReassertTopmost)   # explorer may have moved things
        Invoke-Pump
        Start-Sleep -Milliseconds 60
    }
    return $false
}

function Wait-ForWpe {
    param([int]$TimeoutMs = 45000)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        Test-Abort                  # up to 45s in here -- ESC must get out
        $p = Get-Process -Name wallpaper64, wallpaper32 -ErrorAction SilentlyContinue
        if ($p) {
            # A JUST-STARTED engine needs a moment to finish enumerating monitors
            # and loading its config -- commands sent too early get dropped.
            #
            # !!! BUT ONLY IF IT IS ACTUALLY FRESH !!!
            # This used to be an unconditional 30 x 50ms = 1500ms.  That was fine
            # when the script ran immediately after boot, but the script now sits
            # at the sign-in screen for as long as the user takes to type a PIN,
            # so by the time we get here Wallpaper Engine has usually been up for
            # many seconds -- and every one of those 1500ms is the user staring
            # at a black screen.  Measured 2026-10-07: login -> animation was
            # 5.07s, and this function was 2.06s of it.
            #
            # Black Shark is still suppressed below either way.
            $ageSec = 0
            try { $ageSec = ((Get-Date) - $p[0].StartTime).TotalSeconds } catch { }
            if ($ageSec -lt 5) {
                for ($j = 0; $j -lt 30; $j++) {
                    Test-Abort
                    [void](Hide-BlackShark)
                    [void](Sync-Curtains)
                    Invoke-Pump
                    Start-Sleep -Milliseconds 50
                }
            } else {
                Write-Log ("  wallpaper engine has been up {0:N0}s -- no settle needed" -f $ageSec)
            }
            return $true
        }
        [void](Hide-BlackShark)
        [void](Sync-Curtains -ReassertTopmost)
        Invoke-Pump
        Start-Sleep -Milliseconds 60
    }
    return $false
}

# ---------------------------------------------------------------------------
#  Black Shark equipment box
#
#  It auto-starts from an HKLM Run entry and pops a full window, which wrecks
#  the boot animation.  That Run entry cannot be removed from here (HKLM needs
#  elevation -- verified 2026-10-03: "administrator = False").  So instead we
#  launch it ourselves and minimise it the instant its window appears, while
#  the curtain still covers the screen.
# ---------------------------------------------------------------------------

$script:BlackSharkExe = 'C:\Program Files (x86)\BlackSharkEquipmentBox\BlackSharkEquipmentBox.exe'

function Hide-BlackShark {
    $p = Get-Process -Name 'BlackSharkEquipmentBox' -ErrorAction SilentlyContinue |
         Where-Object { $_.MainWindowHandle -ne 0 } |
         Select-Object -First 1
    if (-not $p) { return $false }
    $h = $p.MainWindowHandle
    if ([WB]::IsIconic($h)) { return $true }
    if (-not [WB]::IsWindowVisible($h)) { return $false }
    # WM_SYSCOMMAND(0x0112) + SC_MINIMIZE(0xF020) == clicking the "-" button
    [void][WB]::PostMessage($h, 0x0112, [IntPtr]0xF020, [IntPtr]::Zero)
    return $true
}

function Start-BlackShark {
    if (-not (Test-Path $script:BlackSharkExe)) {
        Write-Log "  blackshark: exe not found, skipping"
        return
    }
    if (Get-Process -Name 'BlackSharkEquipmentBox' -ErrorAction SilentlyContinue) {
        Write-Log "  blackshark: already running"
        return
    }
    # -WindowStyle Minimized asks for a minimised first show; many apps honour it
    Start-Process -FilePath $script:BlackSharkExe -WindowStyle Minimized -ErrorAction SilentlyContinue
    Write-Log "  blackshark: launched (minimised)"
}

# ---------------------------------------------------------------------------
#  Wait out the intro, with two side jobs running at the same time:
#    * bail out early if the skip key (ESC) is held
#    * keep minimising Black Shark the moment its window shows up
#  GetAsyncKeyState is a global poll, so the hotkey works regardless of focus.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
#  Diagnostic evidence capture
#
#  Saves a screenshot so a failed boot can be diagnosed AFTER the fact.  The
#  log alone is not enough: it records the commands we sent, not what ended up
#  on screen.  On 2026-10-04 and again on 2026-10-07 every log line looked
#  correct yet the user saw only black -- and there was no way to tell whether
#  the window was missing, behind the curtain, or simply not rendering.
#
#  One PNG per run, overwritten each time.  Pass -NoDiagShot to skip.
# ---------------------------------------------------------------------------

# (set at the top of the script, next to the other path defaults -- see the
#  $PSScriptRoot note in param())

function Save-DiagShot {
    param([string]$Tag = 'shot')
    if ($NoDiagShot) { return $false }
    try {
        if (-not (Test-Path $script:DiagDir)) {
            [void](New-Item -ItemType Directory -Path $script:DiagDir -Force)
        }
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        # Live primary rect, not Screen.PrimaryScreen -- that one is cached and
        # can still describe the pre-logon display mode (see the interop note).
        $b = Get-ScreenBounds
        $bmp = New-Object System.Drawing.Bitmap($b.W, $b.H)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.X, $b.Y, 0, 0, (New-Object System.Drawing.Size($b.W, $b.H)))
        $path = Join-Path $script:DiagDir ("boot_{0}.png" -f $Tag)
        $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $bmp.Dispose()
        # Log the file NAME only: this log is written as ASCII on purpose, and
        # the component lives under a non-ASCII path, so a full path would show
        # up as "D:\?????\????\diag\...".
        Write-Log ("  diag shot -> diag\{0}" -f (Split-Path $path -Leaf))
        return $true
    } catch {
        Write-Log ("  diag shot failed: " + $_.Exception.Message)
        return $false
    }
}

# Sample the screen and return the brightest pixel found on a coarse grid.
#
# WHY THIS EXISTS
#   A window handle existing proves nothing.  On a cold logon Wallpaper Engine
#   creates the pop-out with the right title, at the right size, raised above
#   the curtain -- and still shows black, because its renderer has not started
#   yet (or the video is not decoded, or the GPU is not ready).  Every line of
#   the log then reads as success while the user stares at a black screen.
#   That is the 2026-10-04 and 2026-10-07 boot failure.
#
#   So ask the SCREEN, not the window manager.  Same rule the rest of this
#   project runs on: read back the RESULT, never trust the command you sent.
#
# MEASURED 2026-10-07 (16x9 grid over 2560x1440):
#   black curtain / black video frame ..  1 .. 6
#   the 550W logo actually on screen ... 56 .. 112
#   desktop with icons ................. 255
#   => 40 is real drawn content, with a wide margin on both sides.
function Get-ScreenBrightness {
    param([hashtable]$B, [int]$Cols = 16, [int]$Rows = 9)
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        $full = New-Object System.Drawing.Bitmap($B.W, $B.H)
        $gf   = [System.Drawing.Graphics]::FromImage($full)
        $gf.CopyFromScreen($B.X, $B.Y, 0, 0, (New-Object System.Drawing.Size($B.W, $B.H)))
        $small = New-Object System.Drawing.Bitmap($Cols, $Rows)
        $gs    = [System.Drawing.Graphics]::FromImage($small)
        $gs.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $gs.DrawImage($full, 0, 0, $Cols, $Rows)
        $max = 0
        for ($y = 0; $y -lt $Rows; $y++) {
            for ($x = 0; $x -lt $Cols; $x++) {
                $c = $small.GetPixel($x, $y)
                $v = [Math]::Max($c.R, [Math]::Max($c.G, $c.B))
                if ($v -gt $max) { $max = $v }
            }
        }
        $gf.Dispose(); $full.Dispose(); $gs.Dispose(); $small.Dispose()
        return $max
    } catch {
        return -1      # -1 = sampling failed; the caller must NOT read it as content
    }
}

# The curtain is created very early now, before the desktop is even finished
# coming up, so the display configuration may still be settling.  If the virtual
# screen has since grown (an external monitor appeared) the curtain would be
# covering only part of it, with the live wallpaper showing around the edge.
# Re-assert the bounds -- cheap, and a no-op when nothing changed.
# Do not start until the user is actually LOOKING at the desktop.
#
# WHY (measured 2026-10-07 14:39): the "at logon" scheduled task fires as soon
# as the user's SESSION exists, and on this machine that is still the lock /
# sign-in screen asking for a PIN.  The animation ran 14:39:37 -> 14:39:49 with
# "Enter your PIN" on screen the whole time; by the time the user finished
# signing in the animation was long over and all they saw was the ordinary
# Wallpaper Engine wallpaper -- reported as "the animation did not run".
#
# It also silently broke the on-screen check: with the sign-in UI displayed, our
# curtain is not what the screen is showing, so Get-ScreenBrightness was being
# satisfied by the LOCK SCREEN's own content (brightness 78 after only 281 ms,
# where a real confirmation takes 1400-1800 ms and reads 41-56).  The animation
# was declared "on screen" before it had drawn anything.
#
# SIGNAL: LogonUI.exe hosts the sign-in / lock screen.  While it runs, the user
# is not at the desktop yet, so there is nothing to cover and nothing worth
# playing.  Verified on this machine: LogonUI is absent once signed in, while
# LockApp.exe stays running even after sign-in -- so LockApp is useless as a
# test and LogonUI is the one to use.
function Wait-ForUserDesktop {
    param([int]$TimeoutMs = 600000, [int]$StableMs = 300)
    # FAST PATH -- and it matters, because everything here happens BEFORE the
    # curtain comes up, so every millisecond spent here is a millisecond the
    # wallpaper is still on screen (which is the flash we just fixed).
    #
    # If LogonUI is already gone when we look, the sign-in finished BEFORE this
    # script started -- there is no handover in progress, and the settle window
    # below would be a flat 1.2s of dead time.  The settle window only has a job
    # to do when we actually WATCHED LogonUI disappear mid-run.
    #
    # Measured 2026-10-07: without this the curtain landed at start+1564ms
    # (30ms announce + 1200ms settle + ~330ms to build the window); with it, it
    # is back to roughly the old ~350ms.
    if (-not (Get-Process -Name 'LogonUI' -ErrorAction SilentlyContinue)) {
        Write-Log "  sign-in UI already gone -- the user is at the desktop"
        return $true
    }

    $sw        = [Diagnostics.Stopwatch]::StartNew()
    $downSince = 0
    $announced = $false
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        Test-Abort                      # ESC still gets out, even here
        if (Get-Process -Name 'LogonUI' -ErrorAction SilentlyContinue) {
            $downSince = 0
            $announced = $false
        } else {
            if ($downSince -eq 0) {
                $downSince = $sw.ElapsedMilliseconds
                if (-not $announced) {
                    Write-Log ("  sign-in UI gone at {0}ms -- the user is at the desktop" -f $sw.ElapsedMilliseconds)
                    $announced = $true
                }
            }
            # Require it to STAY gone: LogonUI can flicker during the handover.
            if (($sw.ElapsedMilliseconds - $downSince) -ge $StableMs) { return $true }
        }
        [void](Sync-Curtains -ReassertTopmost)
        Invoke-Pump
        Start-Sleep -Milliseconds 200
    }
    # Do NOT carry on.  Playing the intro while the sign-in screen is up is
    # precisely the bug this function exists to prevent, so a timeout here is a
    # failure, not a reason to proceed.  Throwing unwinds to the finally, which
    # takes the curtain back down and leaves an ordinary desktop.
    throw 'the sign-in UI never went away -- refusing to play the intro at a login screen'
}

# Re-apply the curtain to the CURRENT display topology.
#
# Called from every wait loop.  Cheap when nothing changed (GetSystemMetrics +
# EnumDisplayMonitors + a couple of SetWindowPos calls).  When the monitor set
# or a monitor rect changed it resizes the affected window in place, and only
# rebuilds everything if a window died (Windows can destroy a window that was
# created before the logon hand-over -- when that happened the desktop showed
# through and the log still said "curtain up"; see Wait-CurtainCovered).
function Sync-Curtains {
    param([switch]$ReassertTopmost)
    if ($script:Curtains.Count -eq 0) { return $false }

    $mons = @(Get-MonitorRects)
    $changed = $false
    $rebuild = ($mons.Count -ne $script:Curtains.Count)
    if (-not $rebuild) {
        foreach ($c in $script:Curtains) {
            if (-not [WB]::IsWindow($c.Form.Handle)) { $rebuild = $true; break }
            if (-not [WB]::IsWindowVisible($c.Form.Handle)) { $rebuild = $true; break }
        }
    }
    if ($rebuild) {
        # !!! THROTTLE !!!
        # A window that keeps dying (driver reset, someone minimising it, a
        # display change storm) must not turn this into a rebuild loop: each
        # rebuild closes and re-creates a full-screen window (~200ms), and doing
        # that every 30ms would both burn CPU and strobe the screen.
        $now = [Environment]::TickCount
        $tooSoon = ($script:RebuildCount -gt 0) -and (($now - $script:LastRebuildTick) -lt 1000)
        if ($tooSoon -or $script:RebuildCount -ge 12) {
            return $false
        }
        $script:RebuildCount++
        $script:LastRebuildTick = $now
        Write-Log ("  curtain rebuild #{0}: {1} monitor(s) live, {2} window(s) alive" -f `
                   $script:RebuildCount, $mons.Count, $script:Curtains.Count)
        New-Curtain
        return $true
    }

    for ($i = 0; $i -lt $mons.Count; $i++) {
        $m = $mons[$i]
        $c = $script:Curtains[$i]
        $r = $c.Rect
        if (-not ($r.X -eq $m.X -and $r.Y -eq $m.Y -and $r.W -eq $m.W -and $r.H -eq $m.H)) {
            Write-Log ("  curtain resized {0},{1} {2}x{3} -> {4},{5} {6}x{7}" -f `
                       $r.X, $r.Y, $r.W, $r.H, $m.X, $m.Y, $m.W, $m.H)
            $c.Form.Bounds = [System.Drawing.Rectangle]::new(
                ($m.X - $CURTAIN_MARGIN), ($m.Y - $CURTAIN_MARGIN),
                ($m.W + 2 * $CURTAIN_MARGIN), ($m.H + 2 * $CURTAIN_MARGIN))
            $c.Rect = $m
            $changed = $true
        }
        if ($ReassertTopmost) {
            # HWND_TOPMOST = -1, SWP_NOSIZE|SWP_NOMOVE|SWP_NOACTIVATE = 0x13.
            # An explorer window (or the taskbar, which is topmost) created
            # after us can end up above the curtain.
            [void][WB]::SetWindowPos($c.Form.Handle, [IntPtr](-1), 0, 0, 0, 0, 0x0013)
        }
    }
    # !!! NO UNCONDITIONAL REPAINT !!!
    # An earlier version called Invalidate()+Update() on every monitor on every
    # turn, i.e. a forced 2560x1600 repaint at 33Hz for the whole intro -- pure
    # wasted CPU/GPU exactly when the video decoder needs it.  A resize already
    # invalidates the form, and an opaque black window does not need repainting
    # otherwise.
    if ($changed) {
        foreach ($c in $script:Curtains) {
            try { $c.Form.Invalidate(); [void]$c.Form.Update() } catch { }
        }
        Invoke-Pump
    }
    return $changed
}

# Read the SCREEN, per monitor, and report the brightest sampled pixel.
#   0..6   = the black curtain (measured)
#   255    = desktop / wallpaper (measured)
#   -1     = sampling failed; callers must not read that as "covered"
function Test-CurtainCover {
    $worst = 0
    foreach ($m in @(Get-MonitorRects)) {
        $lv = Get-ScreenBrightness -B $m
        if ($lv -lt 0) { return -1 }
        if ($lv -gt $worst) { $worst = $lv }
    }
    return $worst
}

# !!! THE FIX FOR "BLACK DOES NOT COVER, THEN THE INTRO POPS IN" !!!
#
# A window handle is not evidence.  Log 2026-10-21 23:33:59 proves it:
#   curtain up ...  (curtain created 22s before the PIN was entered)
#   sign-in UI gone at 22272ms
#   video confirmed on screen (brightness 255) 180ms after the pop-out opened
# 255 is the DESKTOP.  The curtain window existed, the log called it "up", and
# the screen was showing the live wallpaper: the logon hand-over had either
# dropped the window or was still compositing the lock screen on top of it.  The
# intro then "confirmed" itself against the wallpaper and started late and
# abruptly -- exactly what the user reported.
#
# So: sample every monitor until the screen is actually black, re-asserting (and,
# if that does not help within ~1.2s, REBUILDING) the curtain.  Only then is it
# safe to draw the intro on top.
function Wait-CurtainCovered {
    param([int]$TimeoutMs = 4000, [int]$Max = 24)

    $sw       = [Diagnostics.Stopwatch]::StartNew()
    $logged   = $false
    $rebuild  = $false
    $lastGood = -1
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        Test-Abort
        [void](Sync-Curtains -ReassertTopmost)
        Invoke-Pump
        $lv = Test-CurtainCover
        if ($lv -ge 0 -and $lv -le $Max) {
            Write-Log ("  curtain verified covering every monitor (brightness {0}) at {1}ms" -f $lv, $sw.ElapsedMilliseconds)
            return $true
        }
        $lastGood = $lv
        if (-not $logged) {
            $logged = $true
            Write-Log ("  screen NOT covered yet (brightness {0}) -- re-asserting the curtain" -f $lv)
        }
        # One escalation per wait: a window that exists but is not on screen
        # cannot be fixed with SetWindowPos, so throw it away and build a new one.
        if (-not $rebuild -and $sw.ElapsedMilliseconds -gt 1200) {
            $rebuild = $true
            Write-Log "  rebuilding the curtain (window alive but screen not black)"
            Close-Curtain
            New-Curtain
        }
        Start-Sleep -Milliseconds 80
    }
    Write-Log ("  WARN: curtain still not covering after {0}ms (brightness {1})" -f $TimeoutMs, $lastGood)
    return $false
}

# Optional whole-run video capture, for diagnosing a boot that goes wrong.
#
# Gated on a marker file so it is OFF by default: an ffmpeg encode during logon
# competes for exactly the CPU this animation needs, and the animation is the
# thing we are trying to observe.  Arm it by creating
#   <this folder>\RECORD
# and it writes diag\boot_run.mp4 (16s, 8fps, 480x270 -- small on purpose).
function Start-BootRecorder {
    if ($script:RecProc) { return }
    $flag = Join-Path $PSScriptRoot 'RECORD'
    if (-not (Test-Path $flag)) { return }
    $exe = 'D:\oopz\ffmpeg.exe'
    if (-not (Test-Path $exe)) { Write-Log "  record: ffmpeg not found, skipping"; return }
    if (-not (Test-Path $script:DiagDir)) {
        [void](New-Item -ItemType Directory -Path $script:DiagDir -Force)
    }
    $out = Join-Path $script:DiagDir 'boot_run.mp4'
    $a = "-hide_banner -loglevel error -y -f gdigrab -framerate 8 -i desktop -t 16 " +
         "-vf scale=480:270 -c:v libx264 -preset ultrafast -pix_fmt yuv420p `"$out`""
    try {
        $script:RecProc = Start-Process -FilePath $exe -ArgumentList $a -WindowStyle Hidden -PassThru
        Write-Log "  record: capturing this run to diag\boot_run.mp4"
    } catch {
        Write-Log ("  record: could not start ffmpeg: " + $_.Exception.Message)
    }
}

function Wait-Intro {
    param([int]$Ms, [int]$VkSkip = 0x1B, [switch]$WatchBlackShark)

    $sw       = [Diagnostics.Stopwatch]::StartNew()
    $skipSeen = $false
    $shotDone = $false
    while ($sw.ElapsedMilliseconds -lt $Ms) {
        if (-not $skipSeen -and ([WB]::GetAsyncKeyState($VkSkip) -band 0x8000) -ne 0) {
            Write-Log ("  skip key held -- cutting intro short at {0}ms" -f $sw.ElapsedMilliseconds)
            $skipSeen = $true
            break
        }
        # Evidence shot.  A boot can leave every log line looking perfect yet
        # show nothing on screen, because the log records the commands we SENT,
        # not what was displayed.  Capturing one frame mid-intro means the next
        # failed boot can actually be diagnosed instead of guessed at.
        if (-not $shotDone -and $sw.ElapsedMilliseconds -gt 1500) {
            $shotDone = $true
            [void](Save-DiagShot -Tag 'intro')
        }
        if ($WatchBlackShark) { [void](Hide-BlackShark) }
        # Keep the pop-outs above the curtains and keep the curtains sized to the
        # live topology while the intro plays.  A display change mid-intro (the
        # external screen waking up) would otherwise leave a hole.
        foreach ($nm in $script:PopupNames) { [void](Set-WindowTopmost -Name $nm) }
        [void](Sync-Curtains)
        Invoke-Pump
        Start-Sleep -Milliseconds 40
    }
    return $skipSeen
}

function Invoke-Wpe {
    param([string]$Arguments)
    if (-not (Test-Path $WpeExe)) { Write-Warning "wpe not found: $WpeExe"; return }
    # NOTE: wallpaper64.exe is a GUI-subsystem binary -- it has NO stdout.
    # Never try to read output from it; verify by reading config.json instead.
    #
    # !!! DO NOT USE -Wait !!!
    # -Wait blocks for ~1.1s, and for that whole second none of our code runs.
    # That is a DEAF WINDOW for the escape key, and it cannot be patched by
    # checking again afterwards: GetAsyncKeyState reports the CURRENT state, so
    # a press that starts and ends inside the block is already up by the time
    # we look.  Measured 2026-10-07 -- a 350ms press inside the block was
    # missed even with an immediate check on the very next line.
    # Poll instead, which shrinks the deaf window from ~1100ms to ~30ms.
    $p = Start-Process -FilePath $WpeExe -ArgumentList $Arguments -WindowStyle Hidden -PassThru
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        while (-not $p.HasExited -and $sw.ElapsedMilliseconds -lt 6000) {
            Test-Abort
            Start-Sleep -Milliseconds 30
        }
    } finally {
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
    }
}

# Open several pop-outs at once (one per monitor).
#
# Each wallpaper64.exe -control call takes ~1.1s to return, and doing them one
# after another would make the second monitor's clip start a full second late.
# So they are started in PARALLEL and then polled together, with the same 30ms
# ESC polling as Invoke-Wpe.
function Invoke-WpeMany {
    param([string[]]$ArgList)
    if (-not (Test-Path $WpeExe)) { Write-Log "  WARN: wpe not found: $WpeExe"; return }
    $procs = @()
    foreach ($a in $ArgList) {
        try {
            $procs += Start-Process -FilePath $WpeExe -ArgumentList $a -WindowStyle Hidden -PassThru
        } catch {
            Write-Log ("  WARN: could not start wpe: " + $_.Exception.Message)
        }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($sw.ElapsedMilliseconds -lt 6000) {
            $alive = @($procs | Where-Object { -not $_.HasExited })
            if ($alive.Count -eq 0) { break }
            Test-Abort
            Start-Sleep -Milliseconds 30
        }
    } finally {
        foreach ($p in $procs) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }
    }
}

# Close every pop-out whose window title starts with the given prefix.
# The guard and the restore path use this, because a run can leave more than one
# pop-out behind (one per monitor) and FindWindow only ever sees the first.
function Close-BootWindows {
    param([string]$Prefix = 'BootIntro', [int]$TimeoutMs = 3000)
    $tops = New-Object System.Collections.ArrayList
    $cb = [WB+EnumProc]{
        param($h, $l)
        if (-not [WB]::IsWindowVisible($h)) { return $true }
        $t = [WB]::Title($h)
        if ($t -and $t.StartsWith($Prefix)) { [void]$tops.Add($h) }
        return $true
    }
    [void][WB]::EnumWindows($cb, [IntPtr]::Zero)
    if ($tops.Count -eq 0) { return $true }

    foreach ($h in $tops) {
        [void][WB]::PostMessage($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
    }
    Write-Log ("  closing {0} pop-out(s) matching '{1}*'" -f $tops.Count, $Prefix)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $left = 0
        foreach ($h in $tops) { if ([WB]::IsWindow($h) -and [WB]::IsWindowVisible($h)) { $left++ } }
        if ($left -eq 0) { return $true }
        Start-Sleep -Milliseconds 120
    }
    return $false
}

# ---------------------------------------------------------------------------
#  The black curtain
#
#  Wallpaper Engine's pop-out window is a per-pixel-alpha layered window.  Its
#  alpha CANNOT be driven with SetLayeredWindowAttributes -- the call reports
#  success, but the window does not actually blend with whatever is behind it.
#  Measured 2026-10-03: over a 3.9s fade the desktop behind the pop-out only
#  went from luminance 2 to 11 (the small rise was the icons fading in, not
#  the wallpaper), then snapped to 97 the instant the pop-out closed.
#
#  So we do not fade the pop-out at all.  We cover the screen with OUR OWN
#  full-screen black WinForms window -- a plain GDI window, where layered
#  alpha works perfectly -- close the pop-out behind it (invisible), and then
#  fade the curtain away.  That gives a genuine "black slowly dissolves into
#  the desktop" reveal.
# ---------------------------------------------------------------------------

# One entry per monitor: @{ Form = <WinForms.Form>; Rect = <live rect> }.
# Declared before any function uses it; New-Curtain fills it.
$script:Curtains = New-Object System.Collections.ArrayList

# Rebuild throttle state (see Sync-Curtains): at most one rebuild per second,
# and never more than 12 in a run.
$script:RebuildCount    = 0
$script:LastRebuildTick = 0

# ---------------------------------------------------------------------------
#  Screen geometry
#
#  The process is per-monitor DPI aware (see the SetProcessDpiAwarenessContext
#  call near the top), so System.Windows.Forms now reports PHYSICAL pixels.
#  That is what Wallpaper Engine's -width/-height want AND what WinForms wants
#  for window placement, so there is one set of numbers for everything.
#
#  Do NOT go back to Win32_VideoController for this: with two monitors it just
#  returns whichever adapter it feels like, and it reports the current display
#  mode rather than the screen it belongs to.
# ---------------------------------------------------------------------------

# Union of EVERY monitor, read LIVE (physical pixels -- the process is
# per-monitor DPI aware).  The curtain uses this for its combined sanity log;
# each curtain window still gets its own monitor rect.
function Get-VirtualScreenBounds {
    $v = [WB]::VirtualRect()
    return @{ X = $v[0]; Y = $v[1]; W = $v[2]; H = $v[3] }
}

# Every monitor, live, as an array of rect hashtables.  Recomputed on every
# call on purpose: see the note in the interop block about WinForms caching.
function Get-MonitorRects {
    $flat = @([WB]::MonitorRects())
    $out  = @()
    for ($i = 0; $i + 3 -lt $flat.Count; $i += 4) {
        $w = [int]$flat[$i + 2]; $h = [int]$flat[$i + 3]
        # A monitor mid-mode-switch can report a 0x0 rect for a moment.  Skip it:
        # a 0x0 curtain window is useless and a 0x0 screen sample throws.
        if ($w -le 0 -or $h -le 0) { continue }
        $out += @{ X = [int]$flat[$i]; Y = [int]$flat[$i + 1]; W = $w; H = $h }
    }
    if ($out.Count -eq 0) { $out = @(Get-VirtualScreenBounds) }
    return $out
}

# The primary monitor = the one whose origin is 0,0 (that is how Windows lays
# out the virtual screen; there is no "primary" flag in the rect list).
function Get-ScreenBounds {
    $mons = @(Get-MonitorRects)
    foreach ($m in $mons) {
        if ($m.X -eq 0 -and $m.Y -eq 0) { return $m }
    }
    return $mons[0]
}

# One monitor by index into the LIVE list.  Out-of-range falls back to the
# primary, so a stale $Monitor value can never produce a window off-screen.
function Get-MonitorBounds {
    param([int]$Index = -1)
    $mons = @(Get-MonitorRects)
    if ($Index -lt 0 -or $Index -ge $mons.Count) { return Get-ScreenBounds }
    return $mons[$Index]
}

# Cheap, allocation-free message pump.  Any loop that waits -- for the desktop,
# for the logon hand-over, for the intro -- must call this, otherwise the
# curtain windows stop processing WM_PAINT / WM_DISPLAYCHANGE and can sit on
# screen unpainted (black-at-creation is not guaranteed after a display change).
function Invoke-Pump {
    try { [System.Windows.Forms.Application]::DoEvents() } catch { }
}

# Signal boot-cover.exe (the fast native cover started by the launcher) that the
# PowerShell curtain is now the one holding the screen, so it may close.
#
# The helper is BELOW our own curtain (it was created first), so stopping it
# early is invisible -- but if our curtain ever failed to paint, the helper is
# the only thing covering the desktop, so it must stay up until the reveal.
# That is why this is called at the start of step 4 and again in the finally,
# never after the login wait.
function Stop-BootCover {
    try {
        $e = [System.Threading.EventWaitHandle]::OpenExisting('Local\BootCoverStop')
        [void]$e.Set()
        $e.Dispose()
    } catch { }
}

# !!! ONE BLACK WINDOW PER MONITOR, NOT ONE SPANNING WINDOW !!!
#
# Why per monitor:
#   * a single window spanning monitors with different scaling gets
#     WM_DPICHANGED / auto-rescaling, and can end up sized for the old layout;
#   * a per-monitor window can be created or resized for one screen without
#     touching the others, so a display change late in the boot does not force
#     a full-screen gap;
#   * the coverage check (Test-CurtainCover) samples each monitor anyway, so
#     the curtain model matches what gets verified.
#
# $CURTAIN_MARGIN: every curtain is a little LARGER than its monitor.  A window
# can extend past the screen edge harmlessly, and the overlap absorbs the 1-2px
# slop that a resolution change or scaling change can introduce.
$CURTAIN_MARGIN = 16

# Wallpaper Engine's -file argument must be ASCII.
#
# wallpaper64.exe accepts a Unicode command line, but its openWallpaper handler
# compares/opens the path in a way that fails for non-ASCII characters: the
# pop-out window is created at the right place and stays black forever.  Verified
# 2026-11-23 with the same clip and window size: ASCII path -> brightness 100,
# path under a Chinese-named folder -> brightness 0.
#
# Resolution order:
#   1. the path is already ASCII            -> use it
#   2. its 8.3 short name is ASCII          -> use that (no copy, no I/O cost)
#   3. copy it to an ASCII-only folder under %LOCALAPPDATA% and use the copy
function Resolve-WpeMediaPath {
    param([string]$Path)

    if ($Path -match '^[\x20-\x7E]+$') { return $Path }

    try {
        $short = [WB]::ShortPath($Path)
        if ($short -and $short -match '^[\x20-\x7E]+$' -and (Test-Path $short)) {
            Write-Log ("  media: using the 8.3 short path ({0})" -f $short)
            return $short
        }
    } catch { }

    $dir = Join-Path $env:LOCALAPPDATA 'wallpaper-boot'
    if ($dir -notmatch '^[\x20-\x7E]+$') { $dir = 'C:\ProgramData\wallpaper-boot' }
    try {
        if (-not (Test-Path $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $dst = Join-Path $dir (Split-Path $Path -Leaf)
        $needCopy = $true
        if (Test-Path $dst) {
            try {
                $a = Get-Item -LiteralPath $Path
                $b = Get-Item -LiteralPath $dst
                if ($a.Length -eq $b.Length -and $a.LastWriteTimeUtc -eq $b.LastWriteTimeUtc) { $needCopy = $false }
            } catch { }
        }
        if ($needCopy) {
            Copy-Item -LiteralPath $Path -Destination $dst -Force
            Write-Log ("  media: copied the clip to an ASCII path ({0})" -f $dst)
        } else {
            Write-Log ("  media: ASCII copy already up to date ({0})" -f $dst)
        }
        return $dst
    } catch {
        Write-Log ("  WARN: could not prepare an ASCII path for the clip: " + $_.Exception.Message)
        return $Path
    }
}

function New-CurtainOne {
    param([hashtable]$B)

    $f = New-Object System.Windows.Forms.Form
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $f.StartPosition   = [System.Windows.Forms.FormStartPosition]::Manual
    # AutoScaleMode None: with per-monitor DPI awareness a form created on (or
    # moved to) a differently-scaled monitor can otherwise be resized by
    # WinForms' own scaling, which would leave a strip of desktop uncovered.
    $f.AutoScaleMode   = [System.Windows.Forms.AutoScaleMode]::None
    $f.Bounds          = [System.Drawing.Rectangle]::new(
        ($B.X - $CURTAIN_MARGIN), ($B.Y - $CURTAIN_MARGIN),
        ($B.W + 2 * $CURTAIN_MARGIN), ($B.H + 2 * $CURTAIN_MARGIN))
    $f.BackColor       = [System.Drawing.Color]::Black
    $f.TopMost         = $true
    $f.ShowInTaskbar   = $false
    $f.Show()
    $f.Update()
    return $f
}

function New-Curtain {
    # !!! SUB-TIMINGS -- this is on the critical path for the boot flash !!!
    # The gap between the desktop appearing and the curtain covering it is the
    # flash the user sees, and the curtain step itself measured anywhere from
    # 721ms to 2136ms across boots 2026-10-08.  The difference matters, so the
    # log now says WHERE the time went instead of one total.
    $tsw  = [Diagnostics.Stopwatch]::StartNew()
    $mark = { param($label) Write-Log ("    [t] {0,-22} {1,5}ms" -f $label, $tsw.ElapsedMilliseconds) }

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    & $mark 'Add-Type WinForms'
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
    & $mark 'Add-Type Drawing'

    $mons = @(Get-MonitorRects)
    & $mark 'live monitor rects'

    Close-Curtain -Quiet
    foreach ($m in $mons) {
        $f = New-CurtainOne -B $m
        [void]$script:Curtains.Add(@{ Form = $f; Rect = $m })
    }
    & $mark 'forms built and shown'

    Invoke-Pump
    Start-Sleep -Milliseconds 120
    Invoke-Pump
    & $mark 'after 120ms settle'

    # Log the real geometry so a multi-monitor boot can be verified from the log
    # alone.  The union line should equal the virtual screen.
    $v = Get-VirtualScreenBounds
    Write-Log ("  curtain union {0},{1}  {2}x{3}  ({4} monitor(s) live)" -f `
               $v.X, $v.Y, $v.W, $v.H, $mons.Count)
    foreach ($c in $script:Curtains) {
        $r = $c.Rect
        Write-Log ("    curtain mon {0},{1} {2}x{3}  hwnd={4}  topmost={5}" -f `
                   $r.X, $r.Y, $r.W, $r.H, $c.Form.Handle, $c.Form.TopMost)
    }
    Write-Log ("  curtain build total: {0}ms" -f $tsw.ElapsedMilliseconds)
}

function Fade-CurtainOut {
    param([int]$Ms = 3000)

    if ($script:Curtains.Count -eq 0) { Fade-ShellIn -Ms $Ms; return }

    # !!! Restore the shell FIRST, while the curtain still hides it !!!
    #
    # Do NOT animate the shell alpha during the fade.  A window with
    # WS_EX_LAYERED attached renders darker than the same window without the
    # style -- even at alpha=255.  Measured 2026-10-03: with the shell layered
    # the desktop sat at luminance ~50 while the un-layered wallpaper was
    # ~106, so the curtain fade appeared to top out at half brightness and then
    # snap the moment the style was detached.
    #
    # So: shell back to normal and un-layered now, then fade ONLY the curtains.
    # The icons are behind them anyway, so they still appear gradually.
    Set-ShellAlpha -Alpha 255 -Detach
    Start-Sleep -Milliseconds 80
    Invoke-Pump

    foreach ($c in $script:Curtains) {
        $h  = $c.Form.Handle
        $ex = [WB]::GetWindowLongPtr($h, $GWL_EXSTYLE)
        [void][WB]::SetWindowLongPtr($h, $GWL_EXSTYLE, [IntPtr]([int64]$ex -bor $WS_EX_LAYERED))
        $okLayer = (([int64]([WB]::GetWindowLongPtr($h, $GWL_EXSTYLE)) -band $WS_EX_LAYERED) -ne 0)
        Write-Log ("  curtain hwnd={0} layered={1}" -f $h, $okLayer)
    }

    # TIME-BASED, not step-based.
    # Each iteration costs ~50ms because Hide-BlackShark calls Get-Process, so a
    # fixed 60-step loop overran badly (asked 3000ms, actually took 4200ms).
    # Driving off a stopwatch makes the fade last $Ms regardless of how
    # expensive one iteration turns out to be.
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $i  = 0
    while ($sw.ElapsedMilliseconds -lt $Ms) {
        # ESC during the fade jumps straight to the end too -- otherwise the
        # keypress only worked while the intro was still playing.
        if (([WB]::GetAsyncKeyState(0x1B) -band 0x8000) -ne 0) {
            Write-Log "  ESC during fade -- jumping straight to the end"
            break
        }
        # LINEAR.  Smoothstep barely moves for the first third of the duration,
        # which read as "nothing is fading".
        $p = [Math]::Min(1.0, $sw.ElapsedMilliseconds / $Ms)
        $a = [byte](255 - [int](255 * $p))
        foreach ($c in $script:Curtains) {
            [void][WB]::SetLayeredWindowAttributes($c.Form.Handle, 0, $a, $LWA_ALPHA)
        }
        if (($i % 5) -eq 0) { [void](Hide-BlackShark) }   # 1-in-5 is enough
        Invoke-Pump
        $i++
        Start-Sleep -Milliseconds 15
    }

    # make sure the final alpha really landed before the windows go away
    foreach ($c in $script:Curtains) {
        [void][WB]::SetLayeredWindowAttributes($c.Form.Handle, 0, [byte]0, $LWA_ALPHA)
    }
    Invoke-Pump
    Start-Sleep -Milliseconds 150
    Invoke-Pump

    Write-Log ("  curtain faded in {0}ms (asked {1}ms)" -f $sw.ElapsedMilliseconds, $Ms)

    Close-Curtain
}

function Close-Curtain {
    param([switch]$Quiet)
    foreach ($c in $script:Curtains) {
        try { $c.Form.Close() } catch { }
    }
    $script:Curtains.Clear()
    if (-not $Quiet) { Invoke-Pump }
}

# Cross-fade: drive the pop-out window's alpha 255 -> 0 while driving the
# shell's alpha 0 -> 255 over the same duration.  The intro ends on black, so
# this reads as "black dissolves into the desktop, and the icons come back".
function Fade-OutWindowInShell {
    param([string]$Name, [int]$Ms = 1200)

    $h = [WB]::FindWindowW($N, $Name)
    $layered = $false
    if ($h -ne [IntPtr]::Zero) {
        $ex = [WB]::GetWindowLongPtr($h, $GWL_EXSTYLE)
        [void][WB]::SetWindowLongPtr($h, $GWL_EXSTYLE, [IntPtr]([int64]$ex -bor $WS_EX_LAYERED))
        $layered = (([int64]([WB]::GetWindowLongPtr($h, $GWL_EXSTYLE)) -band $WS_EX_LAYERED) -ne 0)
    }
    Write-Log ("  fade: hwnd={0} layered={1}" -f $h, $layered)

    if (-not $layered) {
        # could not make the pop-out translucent -- fall back to a plain fade-in
        Fade-ShellIn -Ms $Ms
        return
    }

    $steps = 60
    $stepMs = [int]($Ms / $steps)
    if ($stepMs -lt 1) { $stepMs = 1 }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 1; $i -le $steps; $i++) {
        $p = $i / $steps
        # smoothstep: slow at both ends, so the jump out of black is gentle
        $eased = $p * $p * (3 - 2 * $p)
        $up = [int](255 * $eased)
        [void][WB]::SetLayeredWindowAttributes($h, 0, [byte](255 - $up), $LWA_ALPHA)
        Set-ShellAlpha -Alpha $up
        Start-Sleep -Milliseconds $stepMs
    }
    [void][WB]::SetLayeredWindowAttributes($h, 0, [byte]0, $LWA_ALPHA)
    Set-ShellAlpha -Alpha 255 -Detach
    Write-Log ("  fade: done in {0}ms (asked {1}ms)" -f $sw.ElapsedMilliseconds, $Ms)
}

function Close-WpeWindow {
    param([string]$Name, [int]$TimeoutMs = 3000)

    $h = [WB]::FindWindowW($N, $Name)
    if ($h -eq [IntPtr]::Zero) { return $true }   # already gone

    # WM_CLOSE = 0x0010.  "-control removeWallpaper -location <name>" does NOT
    # close a playInWindow window (verified 2026-10-03); WM_CLOSE does.
    [void][WB]::PostMessage($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if ([WB]::FindWindowW($N, $Name) -eq [IntPtr]::Zero) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return $false
}

# Lift the Wallpaper Engine pop-out above our own topmost curtain.  The curtain
# goes up FIRST (so the desktop is never visible at logon), which means the
# intro window would otherwise sit behind it.
function Set-WindowTopmost {
    param([string]$Name)
    $h = [WB]::FindWindowW($N, $Name)
    if ($h -eq [IntPtr]::Zero) { return $false }
    $HWND_TOPMOST = [IntPtr](-1)
    $flags = 0x0001 -bor 0x0002 -bor 0x0010 -bor 0x0040   # NOSIZE|NOMOVE|NOACTIVATE|SHOWWINDOW
    return [WB]::SetWindowPos($h, $HWND_TOPMOST, 0, 0, 0, 0, $flags)
}

function Write-Log {
    param([string]$Msg)
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Msg
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding ASCII
}

# ------------------------------------------------------------------ main ----

$LogFile = Join-Path $PSScriptRoot 'wallpaper-boot.log'

# Keep the log bounded: every boot appends, and the old file had grown to 270KB
# with no rotation.  One .old generation is enough for diagnosing a bad boot.
if (Test-Path $LogFile) {
    try {
        if ((Get-Item $LogFile).Length -gt 2MB) { Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force }
    } catch { }
}

Write-Log "=== wallpaper-boot start (pid $PID) ==="
# The fast native cover (boot-cover.exe) is supposed to be started by the
# launcher BEFORE this script.  If it is not there, the script still works, but
# the desktop has been visible for the whole PowerShell startup (~1.1 s here).
try {
    $coverEvt = [System.Threading.EventWaitHandle]::OpenExisting('Local\BootCoverStop')
    $coverEvt.Dispose()
    Write-Log "  fast cover helper: present"
} catch {
    Write-Log "  fast cover helper: NOT running (launched directly?)"
}
# !!! the pre-curtain blind spot !!!
# These are measured from the first line of the script, which is AFTER
# powershell.exe has started and parsed it -- that part still cannot be seen
# from in here.  What they DO cover is the module-level work that used to be
# invisible entirely: the runtime C# compile and the DPI call.
Write-Log ("  [init] C# compile (Add-Type WB): {0}ms   DPI awareness done at {1}ms" -f `
           $script:MsAddType, $script:MsDpi)

if ($RestoreOnly) {
    Set-ShellAlpha -Alpha 255 -Detach
    Write-Log "restore-only: shell alpha back to 255"
    # Close EVERY intro pop-out (one per monitor, BootIntro / BootIntro2 / ...),
    # not just the first one -- the old single-window lookup left the others
    # on screen.
    if (Close-BootWindows -Prefix $WindowName) {
        Write-Log "restore-only: no leftover pop-outs"
    } else {
        Write-Log "restore-only: a pop-out is still alive"
    }
    exit 0
}

# ---- emergency guard -------------------------------------------------------
# Start a second process whose only job is to poll ESC and put the desktop back
# if THIS one wedges.  Called from inside the try, AFTER the curtain is up:
# launching a process costs ~130ms and there is no reason to make the user wait
# for it while the desktop is still on screen.  The curtain coming first also
# means the ~1s it can take that guard's PowerShell to start is invisible.
# The guard must still be up before the shell is HIDDEN, which it is -- hiding
# the shell is what actually damages the desktop.  See wallpaper-boot-guard.ps1.
function Start-Guard {
    $script:GuardPath = Join-Path $PSScriptRoot 'wallpaper-boot-guard.ps1'
    if (-not (Test-Path $script:GuardPath)) {
        Write-Log "  WARN: guard script not found -- ESC will only work inside this process"
        return
    }
    try {
        # -MaxSeconds must OUTLAST the sign-in wait below (up to 10 minutes),
        # otherwise the guard decides this process is wedged, kills it, and
        # drops the curtain while the user is still typing their PIN.
        $gArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$script:GuardPath`" " +
                 "-MainPid $PID -WindowName `"$WindowName`" -MaxSeconds 900"
        $gp = Start-Process -FilePath 'powershell.exe' -ArgumentList $gArgs `
                            -WindowStyle Hidden -PassThru -ErrorAction Stop
        Write-Log ("  guard process started (pid {0})" -f $gp.Id)
    } catch {
        Write-Log ("  WARN: could not start the guard: " + $_.Exception.Message)
    }
}

$hidden = $false
$popupOpen = $false
$script:IntroSkipped = $false      # set by Wait-Intro when ESC is pressed
try {
    Start-BootRecorder      # only does anything when the RECORD marker exists

    # ---- 1. curtain FIRST ------------------------------------------------
    # Order matters more than anything else in this file.
    #
    # The defect the user sees is the GAP between hiding the shell and the
    # curtain arriving.  Hiding the shell takes the icons and the taskbar away,
    # but it cannot touch the wallpaper -- so for the best part of a second the
    # screen shows the wallpaper ALONE.  And Wallpaper Engine auto-starts at
    # logon (general.user.autostart = true), so what is left staring back is a
    # live animated wallpaper, not a static one.
    # Reported 2026-10-07 as "the boot animation flashes the old wallpaper".
    #
    # Raising the curtain before anything else closes that gap outright: the
    # curtain is over BOTH the icons and the wallpaper before either is touched,
    # so there is never a frame where the wallpaper is on screen by itself.
    if (-not $NoFade) {
        [void](New-Curtain)
        Write-Log "curtain up (first thing)"
    }

    Start-Guard             # escape hatch

    # ---- 1b. hide the shell NOW, not after the login wait -----------------
    #
    # !!! THIS IS THE FIX FOR "the icons and taskbar flash on the way in" !!!
    # Reported 2026-10-08: going from the lock screen to the desktop, the
    # desktop icons and the taskbar showed for an instant before the curtain
    # covered them.
    #
    # Why it happened: the curtain covers everything, BUT the shell was not
    # hidden until step 3 -- after Wait-ForUserDesktop -- and the comment there
    # explains that delay was deliberate ("nothing has been hidden, so a hang
    # here does not strand a broken desktop").  The cost was that between the
    # curtain going up and the shell being hidden, the icons and taskbar were
    # still fully drawn.  Measured 2026-10-08: curtain at +721ms, shell hidden
    # at +1025ms, and Wait-ForUserDesktop reported "sign-in UI already gone",
    # so the user was looking at a live desktop the whole time.
    #
    # Hiding it here is safe because Start-Guard has already run: the guard
    # restores the shell on EVERY exit path, including "the main script is
    # already gone", so a hang after this point cannot strand a bare desktop.
    #
    # It is best-effort: if the user is still on the sign-in screen the shell
    # windows may not exist yet, in which case this does nothing and the call
    # in step 3 still does the real work.  That is why BOTH calls stay.
    Set-ShellAlpha -Alpha 0
    # Count the targets DIRECTLY.  An intermediate version logged a counter
    # kept inside Set-ShellAlpha and it read 0 here while this reads 2 at the
    # same instant -- that counter is gone.  Counting from the same call the
    # hider itself uses is the only trustworthy evidence.
    Write-Log ("shell hidden early (before the login wait): {0} window(s)" -f `
               @(Get-ShellTargets).Count)

    # ---- 2. wait until the user is ACTUALLY logged in ---------------------
    #
    # !!! THE CURTAIN IS ALREADY UP, AND THAT IS THE POINT !!!
    # The curtain lives on the USER'S desktop.  While the sign-in screen is on
    # screen that desktop is not being displayed, so the curtain is invisible
    # -- verified 2026-10-07: a screenshot taken mid-animation shows the sign-in
    # screen with no black anywhere on it.  So we can raise it long before the
    # user types their PIN without ever hiding the PIN prompt.
    #
    # The payoff is that the desktop is ALREADY BLACK the instant the user logs
    # in.  Waiting for the login first and raising the curtain afterwards left a
    # measured 1566ms (1200ms settle + ~360ms to build the window) during which
    # the live wallpaper was on screen -- reported as "it shows the wallpaper
    # engine first, then goes black, then plays the animation".
    #
    # Safe to do because Set-ShellAlpha is NOT used until after this: nothing
    # has been hidden, so a hang here does not strand a broken desktop.
    [void](Wait-ForUserDesktop)

    # ---- 3. wait for the desktop, then hide the shell --------------------
    if (-not (Wait-ForDesktop -TimeoutMs 30000)) {
        # Throw, do not exit: exit skips the finally, and there is an opaque
        # curtain on screen now that only the finally will take back down.
        throw 'the desktop icon window never appeared'
    }
    # ---- hide the shell, and KEEP AT IT until it is really hidden --------
    #
    # !!! A SINGLE CALL IS NOT ENOUGH -- reported 2026-10-08 !!!
    # "the icons appear after the lock screen, and THEN the animation starts".
    #
    # Cause: the curtain goes up before explorer has finished building the
    # shell.  Shell_TrayWnd is a TOPMOST window, so the taskbar lands ABOVE
    # the curtain the instant it is created -- which Resync-Curtain's own
    # comment already warns about.  Measured 2026-10-08: the early hide found
    # 0 windows, and the single call below found them only 117ms later; for
    # that gap the taskbar and the icons sat on top of the curtain.  Note
    # Wait-ForUserDesktop takes a FAST PATH when the sign-in is already over,
    # so it does not loop and cannot do this hiding itself.
    #
    # So poll: hide the shell every 25ms until it is actually found.  The
    # first iteration succeeds whenever the shell already exists, so the
    # ordinary case costs nothing; the loop only spins while explorer is
    # still starting, which is exactly the window that was flashing.
    # !!! HOLD, do not poll-and-hope !!!
    # An earlier version polled until the shell was found and gave up after
    # 1.5s -- and the log showed "0 window(s)" even after that, while
    # Wait-ForDesktop (which uses the SAME window lookup) had already
    # succeeded.  Rather than keep guessing at why, this holds for a fixed
    # 2.5s and re-asserts BOTH things on every turn:
    #   * the curtain back to TOPMOST (SetWindowPos) -- so a taskbar that
    #     explorer creates or raises afterwards cannot land above it, which is
    #     the real cause of "the icons appear, then the animation starts"
    #   * the shell at alpha=0, in case it appeared since the last turn
    # Holding costs the viewer nothing: the screen is the black curtain the
    # whole time, so the animation simply starts on a black screen.  That is
    # strictly better than starting sooner with the desktop showing.
    #
    # !!! 2500ms WAS TOO LONG -- shortened 2026-10-08 !!!
    # Reported that same day: "the icons are gone now, but the animation is a
    # bit slow -- you wait on a black screen for a while".  The log showed why
    # the long hold was pointless: the very first check, milliseconds after the
    # curtain went up, already read "[direct count 2]" -- the shell existed and
    # was hidden from the start.  What the hold is really for is repeating the
    # TOPMOST re-assert while explorer finishes, and that race is over long
    # before 2.5s.  1200ms keeps the coverage and gives back 1.3s of black.
    # Tune this one number if the flash ever comes back.
    # 1200 -> 800 (2026-10-08): the shell is already hidden by the time this
    # runs (the log has read "shell hidden early: 2 window(s)" every time), so
    # all this loop really does is repeat the TOPMOST re-assert while explorer
    # settles -- and that race is over well inside 800ms.
    $holdMs = 800
    $holdUntil = (Get-Date).AddMilliseconds($holdMs)
    $iHold = 0
    $handoverMax = -1
    while ((Get-Date) -lt $holdUntil) {
        [void](Sync-Curtains -ReassertTopmost)
        Set-ShellAlpha -Alpha 0
        Test-Abort
        Invoke-Pump
        # !!! WATCH THE HANDOVER, DO NOT JUST HOPE !!!
        # This is the window in which the desktop can appear for a moment even
        # though the curtain window exists (the 2026-10-21 23:33 log showed a
        # 255-brightness sample 180 ms after the pop-out opened).  Sample a few
        # times while the logon transition is finishing, keep the maximum, and
        # log it -- so the next boot's log either proves "black throughout" or
        # names the frame where it was not.
        $iHold++
        if (($iHold % 3) -eq 0) {
            $lv = Test-CurtainCover
            if ($lv -gt $handoverMax) { $handoverMax = $lv }
            if ($lv -ge 0 -and $lv -gt $CoverMax) { [void](Sync-Curtains -ReassertTopmost) }
        }
        Start-Sleep -Milliseconds 30
    }
    if ($handoverMax -ge 0) {
        Write-Log ("handover brightness max = {0}{1}" -f $handoverMax, $(if ($handoverMax -gt $CoverMax) { "  (DESKTOP WAS VISIBLE)" } else { "  (black throughout)" }))
    }
    $hidden = $true
    # Report the DIRECT count.  $script:ShellTouched read 0 here while this
    # count read 2 at the same instant, so that variable is not trustworthy as
    # evidence and is no longer logged -- the shell was in fact found and
    # hidden all along.
    Write-Log ("curtain held on top {0}ms; shell direct count {1} window(s)" -f `
               $holdMs, @(Get-ShellTargets).Count)

    # ---- 3b. PROVE the screen is actually black before drawing on it ------
    #
    # !!! THIS IS THE FIX FOR "black does not cover, then the intro pops in" !!!
    # See the long note on Wait-CurtainCovered.  Short version: a window handle
    # is not evidence.  On 2026-10-21 23:33 the log said "curtain up" and then
    # "video confirmed (brightness 255) 180ms after the pop-out opened" -- the
    # sample was reading the live desktop through/around a curtain that was not
    # on screen.  Sampled proof first, intro second.
    # With -NoFade there is no curtain at all, so there is nothing to verify
    # (and Test-CurtainCover would just be sampling the bare desktop for 4s).
    if (-not $NoFade) {
        $covered = Wait-CurtainCovered -TimeoutMs 4000 -Max $CoverMax
        if (-not $covered) {
            Write-Log "  WARN: proceeding without proof of coverage -- the desktop may have been visible"
        }
    }

    # !!! THIS LINE WAS THE ONLY THING STARTING BLACK SHARK -- REMOVED 2026-10-08 !!!
    #
    # It used to be Start-BlackShark, on the reasoning that the app would
    # auto-start anyway, so it was better to let it finish loading behind the
    # curtain than to have it pop up later.  Both halves of that are wrong now,
    # and it took a Security 4688 audit to see it:
    #
    #   * it does NOT auto-start by itself any more.  Its own Run entry was
    #     removed 2026-10-03, and its self-written autostart points at
    #     Brb02Service, never at itself -- so nothing else brings the toolbox
    #     up.  THIS LINE was the launcher: traced 2026-10-08, the app's parent
    #     process was wallpaper-boot.ps1's own PID (11212 == 0x2bcc).
    #   * the cooler does not need it.  blkshark-fan.py drives the fan over HID
    #     from logon, and the vendor app only pushes a fan setting while its
    #     cooler page is open -- so launching it minimised did nothing for the
    #     fan anyway.
    #
    # Removing it means the toolbox never opens at boot, and there is no large
    # window left that can appear over the curtain.
    # Hide-Black-Shark stays: if the app is started by something else it will
    # still be minimised.
    # Uncomment the next line to bring the old behaviour back -- but expect the
    # toolbox to appear at every boot again, because nothing else starts it.
    # Start-BlackShark

    if ($SkipIntro) {
        for ($i = 0; $i -lt 60; $i++) { Test-Abort; Start-Sleep -Milliseconds 50 }
    }
    else {
        # ---- 2. wait for wallpaper engine --------------------------------
        if (-not (Wait-ForWpe -TimeoutMs 45000)) {
            Write-Log "WARN: wallpaper engine not running; skipping intro"
        }
        else {
            Write-Log "wallpaper engine is up"
        }
        # Last chance to fix the curtain before anything is drawn over it:
        # starting Wallpaper Engine can re-create desktop windows, and the
        # monitor set may only now be final.
        [void](Sync-Curtains -ReassertTopmost)

        # ---- 3. play the intro in a full-screen pop-out window -----------
        #
        # NOTE: we deliberately do NOT switch the desktop wallpaper.
        # Loading a new wallpaper makes Wallpaper Engine steal the foreground,
        # redraw the desktop and briefly re-render at a different zoom.  That
        # was reproduced with ZERO shell manipulation, so it is engine
        # behaviour and cannot be fixed from our side.  A borderless pop-out
        # window covers the screen instead and leaves the desktop wallpaper
        # completely untouched -- no flash, no zoom jump, no focus steal.
        if (Test-Path $Intro) {
            # WPE needs an ASCII -file argument; see Resolve-WpeMediaPath.
            $IntroPlay = Resolve-WpeMediaPath -Path $Intro
            Write-Log ("  intro clip: {0}" -f $IntroPlay)
            # !!! ONE POP-OUT PER ACTIVE MONITOR !!!
            # The old code always played on the PRIMARY monitor.  On this
            # machine the lid can be shut with only the external screen in use
            # (and the other way round), so "primary" is not the same thing as
            # "the screen the user is looking at".  Playing on every live
            # monitor means the animation is always visible, whichever screen
            # survived the logon, and it is what "with or without an external
            # screen" has to mean.  The curtains behind them already cover
            # every monitor, so the sides are black either way.
            $mons = @(Get-MonitorRects)
            if ($Monitor -ge 0 -and $Monitor -lt $mons.Count) {
                $targets = @($mons[$Monitor])
            } else {
                $targets = $mons
            }

            # Distinct window names: BootIntro, BootIntro2, ... so the guard,
            # Close-BootWindows and the ESC path can find them all.  The very
            # first keeps the historical $WindowName (BootIntro).
            $script:PopupNames = @()
            for ($k = 0; $k -lt $targets.Count; $k++) {
                if ($k -eq 0) { $script:PopupNames += $WindowName }
                else { $script:PopupNames += ("{0}{1}" -f $WindowName, ($k + 1)) }
            }
            Write-Log ("intro targets: {0} monitor(s) -> {1}" -f $targets.Count, ($script:PopupNames -join ', '))

            $popupOpen = $true

            # ---- open the pop-out, then PROVE it is actually on screen ------
            #
            # !!! "The window exists" is NOT the success condition !!!
            # Wallpaper Engine is cold at logon.  It will happily create the
            # pop-out with the right title, at the right size, and raise it
            # above the curtain -- and still put no pixels in it for seconds,
            # because the renderer / video decoder / GPU are not ready yet.
            # Every log line then reads as success while the user sees only
            # black.  That is the 2026-10-04 and 2026-10-07 boot failure;
            # manual tests never reproduced it because WE was already warm.
            #
            # So the condition is now: sample the screen until real pixels are
            # there (Get-ScreenBrightness >= $CONTENT_MIN).  If nothing shows
            # within the retry interval, re-send openWallpaper -- a re-send
            # restarts the clip from frame 0, which is exactly what we want.
            $CONTENT_MIN    = 40     # measured -- see Get-ScreenBrightness
            $SAMPLE_MS      = 200    # how often to pay the ~55ms screen sample
            $contentAt      = -1     # ms from the last openWallpaper to real pixels
            $attempts       = 0
            $lastOpen       = 0
            $raisedLogged   = $false
            $nextSample     = 0
            $swTop          = [Diagnostics.Stopwatch]::StartNew()
            $iTop           = 0     # loop counter, used to pace the curtain re-assert

            while ($swTop.ElapsedMilliseconds -lt 10000) {
                Test-Abort      # this loop can last 10s -- do not trap the user
                if ($attempts -eq 0 -or ($swTop.ElapsedMilliseconds - $lastOpen) -gt 3000) {
                    $attempts++
                    # Re-read the geometry on every attempt.  The display can
                    # still be settling after the logon hand-over (an external
                    # screen / virtual display coming up), and a pop-out sized
                    # for the old layout is exactly how the animation ends up
                    # in the wrong box.
                    $liveMons = @(Get-MonitorRects)
                    if ($Monitor -ge 0 -and $Monitor -lt $liveMons.Count) { $liveTargets = @($liveMons[$Monitor]) }
                    else { $liveTargets = $liveMons }

                    # Stamp BEFORE the call.  The clip starts ticking as soon
                    # as we hand the command over, not when the (blocking)
                    # wallpaper64.exe process finally returns ~1s later.
                    $lastOpen = $swTop.ElapsedMilliseconds
                    $argList  = @()
                    for ($k = 0; $k -lt $liveTargets.Count -and $k -lt $script:PopupNames.Count; $k++) {
                        $t  = $liveTargets[$k]
                        $nm = $script:PopupNames[$k]
                        Write-Log ("openWallpaper POPUP  '{0}'  monitor {1}/{2}  at {3},{4}  {5}x{6}  (attempt {7})" -f `
                                   $nm, $k, $liveMons.Count, $t.X, $t.Y, $t.W, $t.H, $attempts)
                        $argList += ("-control openWallpaper -file `"$IntroPlay`"" +
                                     " -playInWindow `"$nm`"" +
                                     " -x $($t.X) -y $($t.Y) -width $($t.W) -height $($t.H)" +
                                     " -borderless -activate")
                    }
                    # Content is proven on the FIRST target (primary by default).
                    $sampleRect = $liveTargets[0]
                    # All pop-outs are started in parallel so they stay in sync.
                    if ($argList.Count -gt 0) { Invoke-WpeMany -ArgList $argList }
                    # !!! Do not miss a press that happened DURING the call !!!
                    # Invoke-WpeMany blocks for up to ~1.1s with none of our code
                    # running.  Without this check an ESC pressed in that window
                    # is simply not seen -- caught live on 2026-10-07, where the
                    # guard had to kill the process instead.
                    Test-Abort
                }
                # Keep every pop-out above our own topmost curtains.
                $raised = 0
                foreach ($nm in $script:PopupNames) {
                    if (Set-WindowTopmost -Name $nm) { $raised++ }
                }
                if ($raised -ge $script:PopupNames.Count -and -not $raisedLogged) {
                    $raisedLogged = $true
                    Write-Log ("  {0} pop-out(s) raised above the curtain after {1}ms" -f $raised, $swTop.ElapsedMilliseconds)
                }

                # Keep the SHELL hidden while we wait for the first frame.
                #
                # !!! DO NOT re-assert the CURTAIN TOPMOST HERE !!!
                # An earlier version called Resync-Curtain on every 10th turn of
                # this loop.  This loop raises the POP-OUT above the curtain on
                # EVERY turn (see Set-WindowTopmost just above), so re-raising
                # the curtain on top made the two alternate -- reported
                # 2026-10-08 as "the 550W animation seems to cover the black
                # screen and then it flashes".  Only the pop-out belongs on top
                # from here on: the curtain's job now is to be the black
                # backdrop BEHIND it.  Sync-Curtains is called WITHOUT
                # -ReassertTopmost for exactly that reason: it only resizes /
                # rebuilds a curtain when the display topology actually changed,
                # and then the pop-outs are raised again on the next turn.
                $iTop++
                if (($iTop % 10) -eq 0) {
                    Set-ShellAlpha -Alpha 0
                    [void](Sync-Curtains)
                }
                # Poll the key OFTEN, sample the screen RARELY.
                # A screen sample costs ~55ms (measured), so doing one per loop
                # turn would stretch the loop to ~160ms -- and a normal ESC tap
                # is shorter than that, so presses get missed.  Tapping ESC is
                # free (GetAsyncKeyState is instant), so check it every turn and
                # only pay for a sample every $SAMPLE_MS.
                if ($swTop.ElapsedMilliseconds -ge $nextSample) {
                    $nextSample = $swTop.ElapsedMilliseconds + $SAMPLE_MS

                    # !!! THE MONITOR WE SAMPLE CAN DISAPPEAR MID-RUN !!!
                    # Undocking / unplugging the screen that was being sampled
                    # makes CopyFromScreen fail forever (-1), no content is ever
                    # "confirmed", and the run then sits on a black screen for
                    # the full 10s + hold.  Re-point the sample at a monitor
                    # that still exists before sampling.
                    $liveNow = @(Get-MonitorRects)
                    $stillThere = $false
                    foreach ($m in $liveNow) {
                        if ($m.X -eq $sampleRect.X -and $m.Y -eq $sampleRect.Y -and
                            $m.W -eq $sampleRect.W -and $m.H -eq $sampleRect.H) { $stillThere = $true; break }
                    }
                    if (-not $stillThere -and $liveNow.Count -gt 0) {
                        if ($Monitor -ge 0 -and $Monitor -lt $liveNow.Count) { $sampleRect = $liveNow[$Monitor] }
                        else { $sampleRect = $liveNow[0] }
                        Write-Log ("  sample monitor changed -> {0},{1} {2}x{3}" -f `
                                   $sampleRect.X, $sampleRect.Y, $sampleRect.W, $sampleRect.H)
                    }

                    $lvl = Get-ScreenBrightness -B $sampleRect
                    # Only believe "content is on screen" if the pop-out window
                    # actually exists.  Without this, a bright sample during the
                    # logon hand-over (desktop / lock-screen image still being
                    # composited) counts as the video -- see Wait-CurtainCovered.
                    $hwndOk = $true
                    foreach ($nm in $script:PopupNames) {
                        if ([WB]::FindWindowW($N, $nm) -eq [IntPtr]::Zero) { $hwndOk = $false; break }
                    }
                    if ($lvl -ge $CONTENT_MIN -and $hwndOk) {
                        $contentAt = [int]$swTop.ElapsedMilliseconds - [int]$lastOpen
                        Write-Log ("  video confirmed on screen (brightness {0}) {1}ms after the pop-out opened" -f $lvl, $contentAt)
                        [void](Save-DiagShot -Tag 'content')
                        break
                    }
                }
                Invoke-Pump
                Start-Sleep -Milliseconds 30
            }

            if ($contentAt -lt 0) {
                # Nothing was ever drawn.  Record the evidence, then carry on
                # so the curtain still comes down and the desktop comes back.
                Write-Log "WARN: 10s and the pop-out never drew a pixel -- the intro was NOT visible"
                [void](Save-DiagShot -Tag 'nointro')
                $contentAt = 0
            }

            # ---- 3b. let the clip PLAY OUT -------------------------------
            #
            # !!! DO NOT time this from the openWallpaper request !!!
            # The old code held $IntroMs (5700ms) counted from the moment the
            # command was handed over, then subtracted however long the video
            # had already been running.  That answers "how long ago did I ASK",
            # not "how much of the clip has played": Wallpaper Engine takes
            # 0.8-1.5s to start decoding on a cold logon, and the subtraction
            # then cut into the tail of the animation -- reported as the
            # animation not finishing.
            #
            # What is actually known: the first bright frame is at 0.20s of the
            # clip, and we just SAW it.  So play IntroContentMs - FirstFrameMs
            # from here, which lands on the end of the content and leaves the
            # rest of the 4s black tail to absorb any lag.  Capped so the total
            # since the request never reaches the clip's 10s loop point.
            $holdMs = $IntroContentMs - $FirstFrameMs
            if ($PSBoundParameters.ContainsKey('IntroMs') -and $IntroMs -gt 0) {
                # Legacy override: -IntroMs is still honoured as "ms since the
                # openWallpaper request", exactly as the old code used it.
                $holdMs = $IntroMs - $contentAt
            }
            $capMs = 9000 - $contentAt
            if ($holdMs -gt $capMs) { $holdMs = $capMs }
            if ($holdMs -lt 1200) { $holdMs = 1200 }
            Write-Log ("intro hold {0}ms  (content {1}ms, first frame {2}ms, confirmed {3}ms after open, cap {4}ms)" -f `
                       $holdMs, $IntroContentMs, $FirstFrameMs, $contentAt, $capMs)

            # ESC cuts the intro short -- and if it was pressed we skip the
            # fade-out too, so one keypress takes you straight to the desktop.
            # The same loop also keeps Black Shark minimised as it appears.
            $script:IntroSkipped = [bool](Wait-Intro -Ms $holdMs -WatchBlackShark)
        } else {
            Write-Log "WARN: intro file missing: $Intro"
        }

        # (the pop-out is closed in step 4 below, after the cross-fade)
    }

    # ---- 4. reveal the desktop -------------------------------------------
    #
    # Order matters, and it is the whole trick:
    #   a) drop OUR OWN opaque black curtain over everything
    #   b) close the Wallpaper Engine pop-out BEHIND the curtain (invisible)
    #   c) fade the curtain away, so black dissolves into the desktop
    #
    # Fading the pop-out itself does not work -- see the note above New-Curtain.
    #
    # The fast native cover must go before the fade: it sits below our curtain,
    # so it is invisible now, but it would still be black after our curtain has
    # faded away.
    Stop-BootCover
    if ($NoFade) {
        if ($popupOpen) { [void](Close-BootWindows -Prefix $WindowName) }
        Set-ShellAlpha -Alpha 255 -Detach
        Write-Log "shell shown instantly (NoFade)"
    }
    elseif ($popupOpen) {
        # The curtain has been up since logon, so closing the pop-outs reveals
        # nothing -- the screen just stays black until the curtain goes.
        # Every pop-out (one per monitor) has to go, not just the first.
        if (Close-BootWindows -Prefix $WindowName) {
            Write-Log "pop-out(s) closed (screen still black behind curtain)"
        } else {
            Write-Log "WARN: a pop-out did not close -- run the restore script"
        }
        if ($script:IntroSkipped) {
            # ESC means ESC: no fade either.
            Set-ShellAlpha -Alpha 255 -Detach
            Close-Curtain
            Write-Log "intro was skipped -- revealed instantly (no fade)"
        } else {
            Write-Log "fading curtain out over ${FadeMs}ms"
            Fade-CurtainOut -Ms $FadeMs
        }
    }
    elseif ($script:Curtains.Count -gt 0) {
        Write-Log "fading curtain out over ${FadeMs}ms"
        Fade-CurtainOut -Ms $FadeMs
    }
    else {
        Write-Log "fading shell in over ${FadeMs}ms"
        Fade-ShellIn -Ms $FadeMs
    }
    Write-Log "shell shown"
    $hidden = $false
}
catch {
    if ($_.Exception -is [System.OperationCanceledException]) {
        Write-Log "ABORT: ESC was pressed -- putting the desktop back, no fade"
    } else {
        Write-Log ("ERROR: " + $_.Exception.Message)
    }
}
finally {
    # Never leave the native cover behind, whatever path got us here.
    Stop-BootCover
    Close-Curtain
    if ($popupOpen) {
        if (-not (Close-BootWindows -Prefix $WindowName)) {
            Write-Log "finally: a pop-out is still alive -- run the restore script"
        } else {
            Write-Log "finally: no leftover pop-outs"
        }
    }
    if ($hidden) {
        Set-ShellAlpha -Alpha 255 -Detach
        Write-Log "finally: shell forced back to alpha=255"
    }
    # Diagnostics recorder (only armed by the RECORD marker).  ffmpeg is started
    # with -t 16, so it would stop by itself -- but if the run ended early (ESC,
    # error) it must not keep capturing / keep a file handle open.
    if ($script:RecProc) {
        try {
            if (-not $script:RecProc.HasExited) { $script:RecProc.Kill(); Write-Log "finally: stopped the recorder" }
        } catch { }
    }
    Write-Log "=== done ==="
}
