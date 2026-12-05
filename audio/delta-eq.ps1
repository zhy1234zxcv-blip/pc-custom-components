# delta-eq.ps1 - apply a Delta Force EQ curve to Voicemeeter Banana's A1 bus,
#                only while the game is running, and restore the previous EQ after.
#
# WHY THIS EXISTS
#   Voicemeeter Banana has a 6-band parametric EQ on every bus, but no
#   per-application profile.  This watcher does that job: it waits for the game
#   process, saves the current Bus A1 EQ, applies the game curve, and puts the
#   old values back when the game exits.
#
# WHAT IT TOUCHES (and what it does not)
#   * only Bus[0] (A1 = the headset output) EQ cells and Bus[0].gain (preamp trim)
#   * the microphone path (Hardware Input 1 -> B1) is never touched, so the
#     Voicemeeter mic fader keeps working exactly as before
#   * the saved state is a JSON file next to this script; restore is exact
#
# !!! REMOTE API GOTCHA !!!
#   VBVMR_SetParameterFloat() returns 0 even when the value is only queued.
#   The change reaches the engine only when the client keeps calling
#   VBVMR_IsParametersDirty().  Without the pump, reads keep returning the old
#   value and nothing is applied (measured 2026-12-05).  Every set below goes
#   through Set-Param, which pumps and verifies.
#
# USAGE
#   powershell -File delta-eq.ps1              watch (default; run at logon)
#   powershell -File delta-eq.ps1 -ApplyNow    apply the preset and exit
#   powershell -File delta-eq.ps1 -RestoreNow  restore the saved state and exit
#
# ASCII ONLY.
param(
    [switch]$ApplyNow,
    [switch]$RestoreNow
)

$ErrorActionPreference = 'Stop'

$Here      = $PSScriptRoot
$LogFile   = Join-Path $Here 'delta-eq.log'
$StateFile = Join-Path $Here 'delta-eq.state.json'
$VmDll     = 'C:\Program Files (x86)\VB\Voicemeeter\VoicemeeterRemote64.dll'

# ---- what to watch ---------------------------------------------------------
# The shipping exe is the actual game.  The launcher / DeltaForceClient.exe are
# deliberately NOT watched: they can sit open for a long time with no game audio.
$GameNames = @('DeltaForceClient-Win64-Shipping')

# ---- the curve -------------------------------------------------------------
# Bus A1, 6 cells.  type 0 = peaking band.  Frequencies/Q are editable per cell.
#
# GOAL: boost ONLY the footstep band, leave everything else stock.
# Delta Force mix (community measurements, e.g. the Bilibili/vgover "三角洲
# 耳机 EQ" guide): footsteps / running / jumping live at 150-300 Hz, knife /
# reload / heal at 2-4 kHz, gunshots around 8 kHz, gear rustle above 10 kHz.
# That is why the first preset (cut 150 Hz, boost 2.5-5 kHz) made reloads and
# guns louder but not footsteps -- it was cutting the footstep band.
# Now: one wide +6 dB peak at 200 Hz (Q 1.2 covers ~130-320 Hz), every other
# cell flat at the stock frequency, so the headset keeps its normal voicing.
$BusIndex = 0            # A1
$BusTrimDb = -2.0        # preamp headroom for the +6 dB boost
$Preset = @(
    @{ f =   50.0; gain = 0.0; q = 3.0; type = 0 },
    @{ f =  200.0; gain = 6.0; q = 1.2; type = 0 },
    @{ f =  800.0; gain = 0.0; q = 3.0; type = 0 },
    @{ f = 2000.0; gain = 0.0; q = 3.0; type = 0 },
    @{ f = 8000.0; gain = 0.0; q = 3.0; type = 0 },
    @{ f = 12000.0; gain = 0.0; q = 3.0; type = 0 }
)

# ---- logging ---------------------------------------------------------------
function Write-DLog {
    param([string]$Msg)
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 256KB)) {
        Move-Item $LogFile ($LogFile + '.old') -Force -ErrorAction SilentlyContinue
    }
    Add-Content -Path $LogFile -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg) -Encoding UTF8
}

# ---- remote API ------------------------------------------------------------
if (-not ('DeltaEqVm' -as [type])) {
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class DeltaEqVm {
    [DllImport(@"$VmDll", CharSet=CharSet.Ansi)] public static extern int VBVMR_Login();
    [DllImport(@"$VmDll", CharSet=CharSet.Ansi)] public static extern int VBVMR_Logout();
    [DllImport(@"$VmDll", CharSet=CharSet.Ansi)] public static extern int VBVMR_GetParameterFloat(string n, out float v);
    [DllImport(@"$VmDll", CharSet=CharSet.Ansi)] public static extern int VBVMR_SetParameterFloat(string n, float v);
    [DllImport(@"$VmDll", CharSet=CharSet.Ansi)] public static extern int VBVMR_IsParametersDirty();
}
"@
}

$script:LoggedIn = $false

function Connect-Vm {
    if ($script:LoggedIn) { return $true }
    $rc = [DeltaEqVm]::VBVMR_Login()
    if ($rc -eq 0 -or $rc -eq 1) {
        $script:LoggedIn = $true
        return $true
    }
    return $false
}

function Disconnect-Vm {
    if ($script:LoggedIn) {
        [void][DeltaEqVm]::VBVMR_Logout()
        $script:LoggedIn = $false
    }
}

# Pump the API until the dirty flag has been seen (or a timeout).
function Invoke-Pump {
    param([int]$Ms = 350)
    if (-not $script:LoggedIn) { return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $Ms) {
        [void][DeltaEqVm]::VBVMR_IsParametersDirty()
        Start-Sleep -Milliseconds 25
    }
}

function Get-Param {
    param([string]$Name)
    if (-not $script:LoggedIn) { return $null }
    $v = 0.0
    $rc = [DeltaEqVm]::VBVMR_GetParameterFloat($Name, [ref]$v)
    if ($rc -ne 0) { return $null }
    return [double]$v
}

# Set one parameter, pump, then read it back.  Returns $true when the engine
# really shows the new value.
function Set-Param {
    param([string]$Name, [double]$Value, [double]$Tol = 0.06)
    if (-not $script:LoggedIn) { return $false }
    # Skip values that already match: applying 60 parameters at game start is
    # otherwise ~8 s of API round-trips for nothing.
    $cur = Get-Param $Name
    if ($null -ne $cur -and [math]::Abs($cur - $Value) -le $Tol) { return $true }
    for ($try = 1; $try -le 3; $try++) {
        [void][DeltaEqVm]::VBVMR_SetParameterFloat($Name, [float]$Value)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 800) {
            [void][DeltaEqVm]::VBVMR_IsParametersDirty()
            $v = Get-Param $Name
            if ($null -ne $v -and [math]::Abs($v - $Value) -le $Tol) { return $true }
            Start-Sleep -Milliseconds 30
        }
    }
    Write-DLog ("WARN: {0} did not take value {1}" -f $Name, $Value)
    return $false
}

function Get-CellName {
    param([int]$Ch, [int]$Cell, [string]$Prop)
    return ("Bus[{0}].eq.channel[{1}].cell[{2}].{3}" -f $BusIndex, $Ch, $Cell, $Prop)
}

# ---- state save / restore --------------------------------------------------
function Read-State {
    if (-not (Test-Path $StateFile)) { return $null }
    try { return (Get-Content $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Save-State {
    $st = @{
        ts      = (Get-Date).ToString('s')
        eqOn    = Get-Param ("Bus[{0}].eq.on" -f $BusIndex)
        busGain = Get-Param ("Bus[{0}].gain" -f $BusIndex)
        cells   = @()
    }
    for ($ch = 0; $ch -lt 2; $ch++) {
        $rows = @()
        for ($c = 0; $c -lt $Preset.Count; $c++) {
            $rows += @{
                on   = Get-Param (Get-CellName $ch $c 'on')
                type = Get-Param (Get-CellName $ch $c 'type')
                f    = Get-Param (Get-CellName $ch $c 'f')
                gain = Get-Param (Get-CellName $ch $c 'gain')
                q    = Get-Param (Get-CellName $ch $c 'q')
            }
        }
        $st.cells += ,$rows
    }
    $st | ConvertTo-Json -Depth 6 | Set-Content -Path $StateFile -Encoding UTF8
    Write-DLog ("state saved -> {0}" -f $StateFile)
}

function Restore-State {
    $st = Read-State
    if (-not $st) { Write-DLog 'restore: no saved state'; return }
    for ($ch = 0; $ch -lt 2; $ch++) {
        $rows = @($st.cells[$ch])
        for ($c = 0; $c -lt $rows.Count; $c++) {
            $r = $rows[$c]
            [void](Set-Param (Get-CellName $ch $c 'f')    ([double]$r.f))
            [void](Set-Param (Get-CellName $ch $c 'type') ([double]$r.type))
            [void](Set-Param (Get-CellName $ch $c 'q')    ([double]$r.q))
            [void](Set-Param (Get-CellName $ch $c 'gain') ([double]$r.gain))
            [void](Set-Param (Get-CellName $ch $c 'on')   ([double]$r.on))
        }
    }
    if ($null -ne $st.busGain) { [void](Set-Param ("Bus[{0}].gain" -f $BusIndex) ([double]$st.busGain)) }
    [void](Set-Param ("Bus[{0}].eq.on" -f $BusIndex) ([double]$st.eqOn))
    Write-DLog 'state restored'
}

function Apply-Preset {
    if (-not (Connect-Vm)) { Write-DLog 'apply: Voicemeeter not reachable'; return $false }

    if (-not (Test-Path $StateFile)) { Save-State }
    else { Write-DLog 'apply: saved state already exists (previous run?) -- reusing it' }
    $st = Read-State
    if (-not $st) { Write-DLog 'apply: state unreadable'; return $false }

    # !!! The trim must be applied to the SAVED gain, not to the current one !!!
    # Re-applying while the game is already running (watcher restart) would
    # otherwise subtract the trim again on every pass.
    $baseGain = $null
    if ($null -ne $st.busGain) { $baseGain = [double]$st.busGain }
    else { $baseGain = Get-Param ("Bus[{0}].gain" -f $BusIndex) }
    if ($null -ne $baseGain) {
        [void](Set-Param ("Bus[{0}].gain" -f $BusIndex) ($baseGain + $BusTrimDb))
    }

    for ($ch = 0; $ch -lt 2; $ch++) {
        for ($c = 0; $c -lt $Preset.Count; $c++) {
            $p = $Preset[$c]
            [void](Set-Param (Get-CellName $ch $c 'f')    $p.f)
            [void](Set-Param (Get-CellName $ch $c 'type') $p.type)
            [void](Set-Param (Get-CellName $ch $c 'q')    $p.q)
            [void](Set-Param (Get-CellName $ch $c 'gain') $p.gain)
            [void](Set-Param (Get-CellName $ch $c 'on')   1)
        }
    }
    [void](Set-Param ("Bus[{0}].eq.on" -f $BusIndex) 1)
    Write-DLog ("applied preset: " + (($Preset | ForEach-Object { "{0}Hz {1:+0;-0}dB" -f $_.f, $_.gain }) -join ', '))
    return $true
}

# ---- watch mode ------------------------------------------------------------
function Test-Game {
    foreach ($n in $GameNames) {
        $p = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($p) { return $true }
    }
    return $false
}

if ($ApplyNow) {
    if (Connect-Vm) { [void](Apply-Preset); Disconnect-Vm }
    exit 0
}

if ($RestoreNow) {
    if (Connect-Vm) { Restore-State; Disconnect-Vm }
    exit 0
}

# single instance for the watcher
$mutex = New-Object System.Threading.Mutex($false, 'DeltaForceEqWatcher')
if (-not $mutex.WaitOne(0)) { exit 0 }

Write-DLog ("watcher started (bus A{0}, game: {1})" -f ($BusIndex + 1), ($GameNames -join ', '))

$applied = $false
$lastAlive = $false

while ($true) {
    try {
        $alive = Connect-Vm
        if (-not $alive) {
            if ($lastAlive) { Write-DLog 'Voicemeeter went away -- waiting for it'; $lastAlive = $false }
            Disconnect-Vm
            $applied = $false          # engine restarted: preset is gone
            Start-Sleep -Seconds 2
            continue
        }
        if (-not $lastAlive) {
            Write-DLog 'Voicemeeter reachable'
            $lastAlive = $true
            # A fresh engine has default EQ; if the game is already running,
            # the next pass applies it again.
            if ($applied) { $applied = $false }
        }

        $game = Test-Game
        if ($game -and -not $applied) {
            if (Apply-Preset) { $applied = $true; Write-DLog 'game detected -> EQ on' }
        }
        elseif (-not $game -and $applied) {
            Restore-State
            Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
            $applied = $false
            Write-DLog 'game exited -> EQ restored'
        }

        [void][DeltaEqVm]::VBVMR_IsParametersDirty()
        Start-Sleep -Seconds 2
    }
    catch {
        Write-DLog ("loop error: " + $_.Exception.Message)
        Start-Sleep -Seconds 3
    }
}
