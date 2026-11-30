# voicemeeter-silent.ps1 -- ASCII ONLY
#
# Keep Voicemeeter's window OFF the screen when it auto-starts at logon.
#
# WHY A WATCHER INSTEAD OF A SETTING
#   Voicemeeter's own menu already has "Show App On Startup", and on this
#   machine it is already UNCHECKED -- and the window still comes up.  There is
#   nothing to flip from outside the app either: its UI options are not in the
#   settings XML (that only carries MonitorOnSEL / SliderRelative), and
#   HKCU\Software\VB-Audio does not exist at all (the HKLM key of that name
#   holds audio driver parameters only).
#
#   Setting the Startup shortcut's "Run" to Minimised does NOT help either --
#   proven 2026-10-07: Voicemeeter ignores STARTUPINFO and shows itself anyway.
#
#   So this does what the boot script does for Black Shark: watch for the window
#   and minimise it.  Voicemeeter has "System Tray" enabled, so minimising sends
#   it to the tray, which is where it belongs.
#
# !!! WHY THIS RETRIES -- DO NOT SIMPLIFY BACK TO A SINGLE ATTEMPT !!!
#   The first version posted SC_MINIMIZE once, read the result back, and gave up.
#   On the 2026-10-07 14:15 boot it FAILED:
#       14:17:15.235  voicemeeterpro: window seen at 52690ms, minimised -> iconic=False
#   The message was delivered, but Voicemeeter was still initialising and showed
#   its window again a moment later, so the minimise did not stick.
#   The mechanism itself is fine -- minutes later, on a settled window, the same
#   call returns iconic=True within 200ms.  It is purely a race at startup.
#   So: post, READ BACK, and post again until the window stays down.
#
# WHAT THIS DELIBERATELY DOES NOT DO
#   It NEVER launches Voicemeeter.  The Startup-folder shortcut is still what
#   starts it, and this only reacts afterwards.  That matters: an audio mixer is
#   not something to make fragile for the sake of a cosmetic fix.  If this
#   script is killed, deleted or simply fails, audio is completely unaffected --
#   the worst case is a window on screen, i.e. exactly how it behaves today.
#
#   It also stops once the window has STAYED minimised, and gives up after
#   $Seconds.  A watcher that kept running would fight the user every time they
#   opened Voicemeeter on purpose.
#
# UNDO
#   reg delete "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" /v VoicemeeterSilent /f
#
# Called by voicemeeter-silent.vbs (no console window).  Log: voicemeeter-silent.log

param(
    [int]$Seconds      = 240,   # how long to keep watching for the window
    [int]$StableMs     = 5000,  # must stay minimised this long before we stop
    [int]$MaxAttempts  = 12,
    [string[]]$Names = @(
        'voicemeeterpro', 'voicemeeterpro_x64',
        'voicemeeter',    'voicemeeter_x64'
    )
)

$ErrorActionPreference = 'SilentlyContinue'

$LogFile = Join-Path $PSScriptRoot 'voicemeeter-silent.log'
function Write-VLog {
    param([string]$Msg)
    Add-Content -Path $LogFile -Value ("{0}  {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $Msg) -Encoding ASCII
}

if (-not ('VS' -as [type])) {
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class VS {
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", SetLastError=true)]
    public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
}
"@
}

$WM_SYSCOMMAND = 0x0112
$SC_MINIMIZE   = 0xF020

Write-VLog ("=== watch start (up to {0}s, stable {1}ms, max {2} attempts) ===" -f $Seconds, $StableMs, $MaxAttempts)

$sw       = [Diagnostics.Stopwatch]::StartNew()
$attempts = 0
$downSince = 0     # when the window was last seen minimised, 0 = not down

while ($sw.ElapsedMilliseconds -lt ($Seconds * 1000)) {

    $p = Get-Process -Name $Names -ErrorAction SilentlyContinue |
         Where-Object { $_.MainWindowHandle -ne 0 } |
         Select-Object -First 1

    if ($p) {
        # Re-resolve every pass: Voicemeeter's window handle is NOT stable
        # across runs (seen 66900, then 263518), and a splash or a re-created
        # window would otherwise leave us minimising a handle that is gone.
        $h = $p.MainWindowHandle

        if ([VS]::IsIconic($h)) {
            if ($downSince -eq 0) { $downSince = $sw.ElapsedMilliseconds }
            if (($sw.ElapsedMilliseconds - $downSince) -ge $StableMs) {
                Write-VLog ("window stayed minimised for {0}ms after {1} attempt(s) -- done" -f $StableMs, $attempts)
                exit 0
            }
        }
        else {
            $downSince = 0            # it came back up -- start the clock over
            if ([VS]::IsWindowVisible($h)) {
                if ($attempts -ge $MaxAttempts) {
                    Write-VLog ("gave up after {0} attempts -- window is still visible" -f $attempts)
                    exit 0
                }
                $attempts++
                # WM_SYSCOMMAND + SC_MINIMIZE == clicking the "-" button.
                # Post, do not Send: we must not block on another process.
                [void][VS]::PostMessage($h, $WM_SYSCOMMAND, [IntPtr]$SC_MINIMIZE, [IntPtr]::Zero)
                Start-Sleep -Milliseconds 350
                # READ IT BACK.  "I posted the message" is not evidence it worked,
                # and on the very first boot run it silently did not.
                Write-VLog ("attempt {0} at {1}ms: posted SC_MINIMIZE -> iconic={2}" -f `
                            $attempts, $sw.ElapsedMilliseconds, [VS]::IsIconic($h))
            }
        }
    }
    Start-Sleep -Milliseconds 250
}

Write-VLog ("watch window of {0}s ended -- exiting" -f $Seconds)
