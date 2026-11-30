# esc-watch.ps1 - global ESC x3 trigger that launches rescue.ps1.
#
# 2026-11-22 rewrite: the old build logged "started" and then went silent, so a
# dead loop looked identical to a healthy one. This build
#   - wraps every iteration in try/catch and logs the first failure
#   - writes a heartbeat line every 60 s so liveness is visible
#   - logs how many presses it has seen when a rescue fires
# ESC is polled with GetAsyncKeyState, so it is never stolen from other apps.
# ASCII only.
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'esc-watch.log'
$rescue = Join-Path $root 'rescue.ps1'
if ((Test-Path $log) -and ((Get-Item $log).Length -gt 128KB)) { Move-Item $log ($log + '.old') -Force -ErrorAction SilentlyContinue }
function Log([string]$m) { Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class EscKey {
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
}
'@

# single instance: a second watcher would fire the rescue twice
$mutex = New-Object System.Threading.Mutex($false, 'DSHEscWatch')
if (-not $mutex.WaitOne(0)) { exit 0 }

# Trigger modes:
#   hold  - ESC held down for HOLD_MS (default). Games never do this; panic does.
#   tap3  - three taps within 1.5 s (the old behaviour, easy to hit by accident).
$TRIGGER_MODE = 'hold'
$HOLD_MS = 1500

Log ("esc-watch started (mode=" + $TRIGGER_MODE + ", hold=" + $HOLD_MS + "ms)")
$wasDown = $false
$held = $false
$fired = $false
$holdStart = Get-Date
$count = 0
$first = [datetime]::MinValue
$lastBeat = Get-Date
$errLogged = $false

while ($true) {
    try {
        $down = (([EscKey]::GetAsyncKeyState(0x1B)) -band 0x8000) -ne 0

        if ($TRIGGER_MODE -eq 'hold') {
            # Fire the moment the hold threshold is reached - the user must not have to
            # release the key first. $fired stays true until the key comes up, so one
            # long press triggers exactly one rescue.
            if ($down -and -not $held) { $held = $true; $holdStart = Get-Date; $fired = $false }
            if ($down -and $held -and -not $fired) {
                $ms = ((Get-Date) - $holdStart).TotalMilliseconds
                if ($ms -ge $HOLD_MS) {
                    $fired = $true
                    Log ("ESC held " + [int]$ms + " ms -> launching rescue (no release needed)")
                    try { Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$rescue) }
                    catch { Log ("launch failed: " + $_.Exception.Message) }
                }
            }
            if (-not $down) { $held = $false }
        }
        else {
            if ($down -and -not $wasDown) {
                $now = Get-Date
                if ($count -eq 0 -or ($now - $first).TotalSeconds -gt 1.5) { $count = 1; $first = $now }
                else { $count++ }
                if ($count -ge 3) {
                    Log "ESC x3 -> launching rescue"
                    try { Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$rescue) }
                    catch { Log ("launch failed: " + $_.Exception.Message) }
                    $count = 0
                    Start-Sleep -Seconds 3
                }
            }
        }
        $wasDown = $down
        if (((Get-Date) - $lastBeat).TotalSeconds -ge 60) { Log "alive (presses so far in window: $count)"; $lastBeat = Get-Date }
        $errLogged = $false
    } catch {
        if (-not $errLogged) { Log ("loop error: " + $_.Exception.Message); $errLogged = $true }
    }
    Start-Sleep -Milliseconds 90
}
