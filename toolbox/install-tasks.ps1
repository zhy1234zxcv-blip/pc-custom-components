# install-tasks.ps1 - register the five scheduled tasks this repo needs.
#
# Run it as admin (it self-elevates).  It discovers the component folders by the
# files they contain, so no folder name or drive letter is hard-coded.
#
# Tasks:
#   WallpaperBootIntro  at logon   boot-cover.exe + wallpaper-boot.ps1
#   DSH-StreamGuard     at logon   stream-guard.ps1
#   DSH-PrivacyTray     at logon   dsh-privacy-tray.exe
#   DSH-EscRescue       at logon   esc-watch.ps1
#   DeltaForceEQ        at logon   audio\delta-eq.ps1 (Voicemeeter A1 EQ while Delta Force runs)
#
# All five are registered with:
#   * DisallowStartIfOnBatteries = false  (the old boot task refused to run on battery)
#   * StopIfGoingOnBatteries     = false  (a laptop switching to battery mid-boot
#                                          used to kill the animation and could
#                                          leave the shell hidden)
#   * StartWhenAvailable         = true
#   * ExecutionTimeLimit         = 0 (unlimited; the guards run until logoff)
$ErrorActionPreference = 'Continue'
$log = Join-Path $PSScriptRoot 'install-tasks.log'
function L([string]$m) { Add-Content $log ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $PSCommandPath)
    exit 0
}

L '==== install tasks ===='
$base = Split-Path $PSScriptRoot -Parent
L ('base = ' + $base)

function Find-Dir([string]$marker) {
    return (Get-ChildItem $base -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path (Join-Path $_.FullName $marker) } |
            Select-Object -First 1)
}

$boot = Find-Dir 'wallpaper-boot-launch.vbs'
$priv = Find-Dir 'stream-guard.ps1'
$resc = Find-Dir 'esc-watch.ps1'
$eq   = Find-Dir 'delta-eq.ps1'

if (-not $boot -or -not $priv -or -not $resc) {
    L 'ERROR: component folders not found'
    Write-Host 'component folders not found next to toolbox\' -ForegroundColor Red
    exit 1
}

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 0

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"

function Register-AtLogon([string]$name, [string]$vbs) {
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbs + '"')
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    L ("registered " + $name + " -> " + $vbs)
    Write-Host ("  " + $name + " -> " + $vbs)
}

Write-Host 'registering tasks...' -ForegroundColor Yellow
Register-AtLogon 'WallpaperBootIntro' (Join-Path $boot.FullName 'wallpaper-boot-launch.vbs')
Register-AtLogon 'DSH-StreamGuard'    (Join-Path $priv.FullName '_run-stream-guard.vbs')
Register-AtLogon 'DSH-PrivacyTray'    (Join-Path $priv.FullName '_run-privacy-tray.vbs')
Register-AtLogon 'DSH-EscRescue'      (Join-Path $resc.FullName '_run-esc-watch.vbs')

# The EQ watcher is a long-running process; add a 15-minute keep-alive trigger.
# Its single-instance mutex makes the repeat a no-op while it is alive.
if ($eq) {
    $vbs = Join-Path $eq.FullName '_run-delta-eq.vbs'
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbs + '"')
    $keep = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) `
                -RepetitionInterval (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskName 'DeltaForceEQ' -Action $action -Trigger @($trigger, $keep) `
        -Principal $principal -Settings $settings -Force | Out-Null
    L ("registered DeltaForceEQ -> " + $vbs)
    Write-Host ("  DeltaForceEQ -> " + $vbs)
}

# verify
foreach ($n in 'WallpaperBootIntro', 'DSH-StreamGuard', 'DSH-PrivacyTray', 'DSH-EscRescue', 'DeltaForceEQ') {
    $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
    if ($t) { L ($n + ' state=' + $t.State + ' battery=' + $t.Settings.DisallowStartIfOnBatteries) }
    else { L ($n + ' MISSING') }
}
L '==== done ===='
Write-Host 'done. Re-logon (or reboot) to test.' -ForegroundColor Green
