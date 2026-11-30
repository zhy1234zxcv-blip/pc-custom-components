# stream-guard.ps1 - privacy layout while a Sunshine/Moonlight stream is running.
#
# Streaming layout : internal panel only, brightness DIM_LEVEL (0)
# After streaming  : external panel only, brightness restored
#
# v5 (2026-11-22) hardening pass:
#   * single-instance mutex (a second copy exits instead of fighting for the layout)
#   * incremental log reading - the old version re-read the whole sunshine.log every
#     tick, so cost grew with uptime; now only newly appended bytes are parsed
#   * try/catch around the loop + a heartbeat line every 5 minutes, so a dead loop
#     is visible in the log instead of looking healthy
#   * all sleeps short and interruptible; no unbounded collections
#   * log rotation at 256 KB
# It never disables a PnP device, never touches topology beyond /internal and
# /external, and never closes applications.
# ASCII only.
$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$log = Join-Path $root 'stream-guard.log'
$sunLog = 'C:\Program Files\Sunshine\config\sunshine.log'
$DIM_LEVEL = 0
$ENABLE_A1_MUTE = $false   # Voicemeeter remote mute proved unreliable on this build; off by default
$GRACE_SECONDS = 120
$PRESENCE_EXTEND = $true
$PRESENCE_CAP_MIN = 240
$HEARTBEAT_MIN = 5
$OVERRIDE_MIN = 2          # after an ESC rescue, stay quiet this many minutes
$badgeVbs = Join-Path $root '_run-display-badge.vbs'
$escLog = $null
$parentDir = Split-Path $root -Parent
try {
    $sib = Get-ChildItem $parentDir -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'esc-watch.ps1') } | Select-Object -First 1
    if ($sib) { $escLog = Join-Path $sib.FullName 'esc-watch.log' }
} catch {}
$PORTS = @(47984, 47989, 48010)
New-Item -ItemType Directory -Force -Path $root | Out-Null

# ---- single instance -------------------------------------------------------
$mutex = New-Object System.Threading.Mutex($false, 'DSHStreamGuard')
if (-not $mutex.WaitOne(0)) { exit 0 }

if ((Test-Path $log) -and ((Get-Item $log).Length -gt 256KB)) { Move-Item $log ($log + '.old') -Force -ErrorAction SilentlyContinue }
function Log([string]$m) { Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

function Test-EscapeAlive {
    # The escape hatch writes a heartbeat into its own log every 60 s. Cheaper and
    # more reliable than enumerating processes (and it survives pid churn).
    if (-not $escLog -or -not (Test-Path $escLog)) { return $false }
    try {
        $age = (Get-Date) - (Get-Item $escLog).LastWriteTime
        return ($age.TotalMinutes -lt 3)
    } catch { return $false }
}

function Test-OverrideFresh {
    $f = Join-Path $root 'esc-override.flag'
    if (-not (Test-Path $f)) { return $false }
    try {
        $age = (Get-Date) - (Get-Item $f).LastWriteTime
        return ($age.TotalMinutes -lt $OVERRIDE_MIN)
    } catch { return $false }
}

function Test-PrivacyLayout {
    # Real check, read from the OS: exactly one screen and it is the internal one.
    $scr = @([System.Windows.Forms.Screen]::AllScreens)
    if ($scr.Count -ne 1) { return $false }
    return ($scr[0].Bounds.Width -lt 2000)
}

function Set-VmA1Mute([int]$mute) {
    # Voicemeeter's A1 bus is the physical output. Muting it silences the PC while the
    # virtual input (what Sunshine captures) keeps flowing.
    $dll = 'C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll'
    if (-not (Test-Path $dll)) { Log "voicemeeter not installed - skip A1 mute"; return }
    if (-not (Get-Process voicemeeterpro -ErrorAction SilentlyContinue)) { Log "voicemeeter not running - skip A1 mute"; return }
    try {
        if (-not ('VMRguard' -as [type])) {
            Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class VMRguard {
    [DllImport(@"$dll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Login();
    [DllImport(@"$dll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_Logout();
    [DllImport(@"$dll", CallingConvention = CallingConvention.StdCall)] public static extern int VBVMR_SetParameterFloat(string p, float v);
}
"@
        }
        [void][VMRguard]::VBVMR_Login()
        Start-Sleep -Milliseconds 250
        [void][VMRguard]::VBVMR_SetParameterFloat('bus[0].mute', [float]$mute)
        Start-Sleep -Milliseconds 150
        [void][VMRguard]::VBVMR_Logout()
        Log ("A1 mute -> " + $mute)
    } catch { Log ("A1 mute failed: " + $_.Exception.Message) }
}

function Set-DefaultAudio([string]$matchName) {
    try {
        Import-Module AudioDeviceCmdlets -ErrorAction Stop
        $d = Get-AudioDevice -List -ErrorAction Stop | Where-Object { $_.Type -eq 'Playback' -and $_.Name -match $matchName } | Select-Object -First 1
        if ($d) { Set-AudioDevice -Index $d.Index -ErrorAction SilentlyContinue | Out-Null; Log ('default audio -> ' + $d.Name) }
        else { Log ('audio device not found: ' + $matchName) }
    } catch { Log ('audio switch failed: ' + $_.Exception.Message) }
}

function Start-Badge {
    try {
        $me2 = $PID
        $n = (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.ProcessId -ne $me2 -and $_.CommandLine -match 'display-badge' } | Measure-Object).Count
        if ($n -gt 0) { return }
        if (Test-Path $badgeVbs) { Start-Process wscript.exe -ArgumentList ('"' + $badgeVbs + '"') -WindowStyle Hidden; Log 'display badge started' }
    } catch { Log ('badge start failed: ' + $_.Exception.Message) }
}

function Set-PcOutputMuted([bool]$mute) {
    # Mute the physical headset endpoint. AudioDeviceCmdlets can only mute the DEFAULT
    # device, so: switch default to the endpoint -> mute -> switch back.
    try {
        Import-Module AudioDeviceCmdlets -ErrorAction Stop
        $all = Get-AudioDevice -List -ErrorAction Stop | Where-Object { $_.Type -eq 'Playback' }
        $hp = $all | Where-Object { $_.Name -match 'HyperX' } | Select-Object -First 1
        $vm = $all | Where-Object { $_.Name -match '^Voicemeeter Input' } | Select-Object -First 1
        if (-not $hp -or -not $vm) { Log 'pc-mute: endpoints not found'; return }
        Set-AudioDevice -Index $hp.Index | Out-Null
        Start-Sleep -Milliseconds 500
        Set-AudioDevice -PlaybackMute $mute | Out-Null
        Start-Sleep -Milliseconds 300
        Set-AudioDevice -Index $vm.Index | Out-Null
        Log ('pc output mute -> ' + $mute)
    } catch { Log ('pc-mute failed: ' + $_.Exception.Message) }
}

function Get-Brightness {
    try { return [int](Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightness -ErrorAction Stop).CurrentBrightness } catch { return -1 }
}
function Set-Brightness([int]$v) {
    try {
        $m = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightnessMethods -ErrorAction Stop | Select-Object -First 1
        if ($m) { Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{ Timeout = 0; Brightness = $v } | Out-Null; return $true }
    } catch { Log ("brightness set failed: " + $_.Exception.Message) }
    return $false
}

# ---- incremental sunshine.log reader ---------------------------------------
# Sunshine never rotates its log; re-reading it every tick would get slower the
# longer the machine runs. Keep an offset and only parse what was appended.
$script:logPos = 0
$script:lastConnected = $null      # [datetime]
$script:lastDisconnected = $null   # [datetime]

function Update-SunLogState {
    if (-not (Test-Path $sunLog)) { return }
    $fi = New-Object System.IO.FileInfo $sunLog
    $len = $fi.Length
    if ($len -lt $script:logPos) { $script:logPos = 0; $script:lastConnected = $null; $script:lastDisconnected = $null }
    if ($len -eq $script:logPos) { return }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($sunLog, 'Open', 'Read', 'ReadWrite')
        [void]$fs.Seek($script:logPos, 'Begin')
        $reader = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        while (($line = $reader.ReadLine()) -ne $null) {
            if ($line -match 'CLIENT CONNECTED') {
                if ($line -match '^\[(.*?)\]') { $script:lastConnected = [datetime]::Parse($matches[1]) }
            } elseif ($line -match 'CLIENT DISCONNECTED') {
                if ($line -match '^\[(.*?)\]') { $script:lastDisconnected = [datetime]::Parse($matches[1]) }
            }
        }
        $reader.Dispose()
        $script:logPos = $fs.Position
    } catch {
        # file locked or being written: try again next tick
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Test-StreamActive {
    $c = Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -in $PORTS }
    if ($c) { return $true }
    Update-SunLogState
    if ($script:lastConnected -and (-not $script:lastDisconnected -or $script:lastConnected -gt $script:lastDisconnected)) { return $true }
    return $false
}

function Get-ClientIp {
    try {
        $cc = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object {
            $_.LocalPort -in $PORTS -and $_.RemoteAddress -notin @('::', '0.0.0.0', '127.0.0.1', '::1')
        } | Select-Object -First 1
        if ($cc) { return $cc.RemoteAddress }
    } catch {}
    try {
        $n = Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
            $_.IPAddress -like '10.*' -and $_.State -eq 'Reachable' -and $_.IPAddress -notlike '*.255' -and $_.IPAddress -notlike '*.254'
        } | Select-Object -First 1
        if ($n) { return $n.IPAddress }
    } catch {}
    return $null
}

function Enter-Privacy {
    $script:savedBrightness = Get-Brightness
    $script:clientIp = Get-ClientIp
    Log ("stream START (brightness was " + $script:savedBrightness + ", client " + $script:clientIp + ")")
    & "$env:SystemRoot\System32\DisplaySwitch.exe" /internal
    Start-Sleep -Seconds 3
    [void](Set-Brightness $DIM_LEVEL)
    Log ("-> internal only, brightness " + $DIM_LEVEL)
    if ($ENABLE_A1_MUTE) { Set-VmA1Mute 1 }
    Set-PcOutputMuted $true

    try {
        if (Test-Path $badgeVbs) { Start-Process wscript.exe -ArgumentList ('"' + $badgeVbs + '"') -WindowStyle Hidden; Log "display badge started" }
    } catch { Log ("badge start failed: " + $_.Exception.Message) }
}
function Exit-Privacy {
    if ($script:savedBrightness -ge 0) { [void](Set-Brightness $script:savedBrightness); Log ("brightness -> " + $script:savedBrightness) }
    & "$env:SystemRoot\System32\DisplaySwitch.exe" /external
    Start-Sleep -Seconds 3
    Log "-> external only"
    if ($ENABLE_A1_MUTE) { Set-VmA1Mute 0 }
    Set-PcOutputMuted $false

    try {
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'display-badge\.ps1' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Log "display badge stopped"
    } catch { Log ("badge stop failed: " + $_.Exception.Message) }
}

$script:savedBrightness = -1
$script:clientIp = $null
$script:presenceCap = [datetime]::MaxValue
$script:sawGap = $true   # start as if no session was ever seen
$state = 'IDLE'
$graceUntil = [datetime]::MinValue
$nextBeat = (Get-Date).AddMinutes($HEARTBEAT_MIN)
$errLogged = $false

Log ("stream-guard v5 started (dim=$DIM_LEVEL, grace=${GRACE_SECONDS}s, ports=$($PORTS -join ','))")
# startup: clear leftover mute
# A previous run (or a crash) can leave the headset endpoint muted; the mute state
# persists across reboots, so clear it every time the guard starts.
Set-PcOutputMuted $false
Update-SunLogState | Out-Null

while ($true) {
    try {
        $now = Test-StreamActive
        switch ($state) {
            'IDLE' {
                if ($now) {
                    $ovPath = Join-Path $root 'esc-override.flag'
                    $ovFresh = Test-OverrideFresh
                    if ($ovFresh) {
                        # ESC was pressed during this session: stay visible until the client
                        # actually disconnects (Sunshine logs CLIENT DISCONNECTED) and a new
                        # session begins. Comparing timestamps avoids relying on poll luck.
                        $ovTime = $null
                        try { $ovTime = (Get-Item $ovPath).LastWriteTime } catch {}
                        if ($ovTime -and $script:lastDisconnected -and $script:lastDisconnected -gt $ovTime) {
                            Remove-Item $ovPath -Force -ErrorAction SilentlyContinue
                            Log "client disconnected after ESC -> new session, override cleared"
                            $ovFresh = $false
                            $script:ovLog = 0
                        }
                    }
                    if ($ovFresh) {
                        if ($script:ovLog -ne 1) { Log "ESC override active for this session -> keeping the screen visible"; $script:ovLog = 1 }
                    } elseif (-not (Test-EscapeAlive)) {
                        Log "ABORT privacy: ESC watcher heartbeat is stale, refusing to blank the screen"
                    } else {
                        Enter-Privacy
                        $state = 'ACTIVE'
                    }
                }
            }
            'ACTIVE' {
                if (Test-OverrideFresh) {
                    Log "ESC override is fresh -> dropping privacy layout"
                    Exit-Privacy
                    $state = 'IDLE'
                }
                elseif ($now -and ((Get-Date) -gt $script:nextBadgeCheck)) {
                    $script:nextBadgeCheck = (Get-Date).AddSeconds(20)
                    $bn = (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'display-badge' } | Measure-Object).Count
                    if ($bn -eq 0) { Log 'badge missing -> restarting'; Start-Badge }
                }
                elseif ($now -and -not (Test-PrivacyLayout)) {
                    Log "layout drifted away from privacy -> re-asserting"
                    & "$env:SystemRoot\System32\DisplaySwitch.exe" /internal
                    Start-Sleep -Seconds 2
                    [void](Set-Brightness $DIM_LEVEL)
                    Log ("-> internal only, brightness " + $DIM_LEVEL + " (re-assert)")
                }
                elseif (-not $now) {
                    $graceUntil = (Get-Date).AddSeconds($GRACE_SECONDS)
                    $script:presenceCap = (Get-Date).AddMinutes($PRESENCE_CAP_MIN)
                    Log ("stream ended -> grace until " + $graceUntil.ToString('HH:mm:ss'))
                    $state = 'GRACE'
                }
            }
            'GRACE' {
                if (Test-OverrideFresh) {
                    Log "ESC override is fresh -> dropping privacy layout (grace)"
                    Exit-Privacy
                    $state = 'IDLE'
                }
                elseif ($now) {
                    Log "stream resumed inside grace -> keep privacy layout"
                    $state = 'ACTIVE'
                } else {
                    if ($PRESENCE_EXTEND -and $script:clientIp -and ((Get-Date) -lt $script:presenceCap)) {
                        if (Test-Connection -ComputerName $script:clientIp -Count 1 -Quiet -ErrorAction SilentlyContinue) {
                            $graceUntil = (Get-Date).AddSeconds(60)
                        }
                    }
                    if ((Get-Date) -ge $graceUntil) {
                        Exit-Privacy
                        $state = 'IDLE'
                    }
                }
            }
        }
        if ((Get-Date) -ge $nextBeat) {
            Log ("alive, state=" + $state + ", logPos=" + $script:logPos)
            $nextBeat = (Get-Date).AddMinutes($HEARTBEAT_MIN)
        }
        try { Set-Content -LiteralPath (Join-Path $root 'guard-heartbeat.txt') -Value (Get-Date -Format 's') -Encoding ASCII } catch {}
        $errLogged = $false
    } catch {
        if (-not $errLogged) { Log ("loop error: " + $_.Exception.Message); $errLogged = $true }
    }
Start-Sleep -Seconds 4
}
