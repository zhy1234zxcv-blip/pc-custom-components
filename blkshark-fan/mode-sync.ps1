# mode-sync.ps1 - links the MechREVO power mode to the cooler's quiet flag.
#   office(0) / balanced(1)  -> create  <this folder>\blkshark-fan.quiet
#   turbo(2) / custom(3)     -> delete it
# blkshark-fan.py reads that flag and clamps its target rpm.
# ASCII only: the OEM folder name is discovered, never written literally.
$ErrorActionPreference = 'Continue'

$fanDir = $PSScriptRoot
$flag = Join-Path $fanDir 'blkshark-fan.quiet'
$log = Join-Path $fanDir 'mode-sync.log'
$quietModes = @(0, 1)

function Log([string]$m) {
    if ((Test-Path $log) -and ((Get-Item $log).Length -gt 256KB)) { Move-Item $log ($log + '.old') -Force -ErrorAction SilentlyContinue }
    Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8
}

function Find-MainOption {
    $roots = @('C:\Program Files\OEM', 'C:\Program Files (x86)\OEM', 'C:\Program Files', 'C:\Program Files (x86)')
    foreach ($r in $roots) {
        if (-not (Test-Path $r)) { continue }
        $hit = Get-ChildItem $r -Recurse -Filter 'MainOption.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

$mutex = New-Object System.Threading.Mutex($false, 'DSHFanModeSync')
if (-not $mutex.WaitOne(0)) { exit 0 }

$conf = Find-MainOption
if (-not $conf) { Log "ABORT: MainOption.json not found"; exit 1 }
Log ("config: " + $conf)

$last = $null
while ($true) {
    try {
        $json = Get-Content $conf -Raw -Encoding UTF8 | ConvertFrom-Json
        $mode = [int]$json.OperatingMode
        if ($mode -ne $last) {
            $wantQuiet = $quietModes -contains $mode
            if ($wantQuiet) {
                if (-not (Test-Path $flag)) { New-Item -ItemType File -Path $flag -Force | Out-Null }
                Log ("mode=" + $mode + " -> QUIET (flag set)")
            } else {
                if (Test-Path $flag) { Remove-Item $flag -Force -ErrorAction SilentlyContinue }
                Log ("mode=" + $mode + " -> NORMAL (flag cleared)")
            }
            $last = $mode
        }
    } catch {
        Log ("read failed: " + $_.Exception.Message)
    }
    Start-Sleep -Seconds 3
}
