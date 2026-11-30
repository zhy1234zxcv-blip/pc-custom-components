# blkshark-fan-task.ps1 -- put the cooler controller on a scheduled task. ASCII ONLY.
#
# WHY A TASK INSTEAD OF THE Run KEY
#   Since 2026-10-07 the controller also reads the laptop's own embedded
#   controller -- temperature, fan rpm, fan duty -- through uniwill_ec.py.
#   Reading the EC requires administrator: the ACPI\PNP0C14 device refuses a
#   non-elevated access (measured: OLE error 0x80041003).
#
#   The old autostart was HKCU\...\Run, which cannot elevate without raising
#   a UAC prompt at every logon.  A scheduled task with RunLevel Highest
#   starts it elevated with no prompt at all.
#
#   The Run entry is therefore REMOVED, so only one copy ever runs -- two
#   controllers would fight over the same HID device.
#
# KEEP-ALIVE
#   A second, repeating trigger makes the task re-launch the controller if it
#   is ever not running.  MultipleInstances is IgnoreNew, so the repeat does
#   nothing at all while the controller is alive; it only acts as a restart.
#   This exists because the controller was observed to disappear silently
#   once (log simply stopped, no error, no pythonw process).
#
# USAGE
#   -VerboseOut is implicit; -Remove undoes everything and puts the Run key
#   back.  Run it through task-install.bat, which elevates.

param([switch]$Remove)

$ErrorActionPreference = 'Stop'

# Everything is resolved from this script's own folder, so the repo works from
# any drive / any folder name.  (The original lived at D:\BlksharkFan and had
# that path written into the task action.)
$Base     = $PSScriptRoot
$TaskName = 'BlksharkFan'
$Script   = Join-Path $Base 'blkshark-fan.py'
$WorkDir  = $Base
$RunKey   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunValue = 'BlksharkFan'
$VbsPath  = Join-Path $Base 'blkshark-fan.vbs'
$BakDir   = Join-Path $Base 'backup'
$BakFile  = Join-Path $BakDir 'blkshark-fan-Run-backup.reg'

# pythonw.exe discovery: the installer used to assume one exact path.
function Find-PythonW {
    $cands = @()
    if ($env:LOCALAPPDATA) {
        foreach ($ver in 'Python313', 'Python312', 'Python311', 'Python310') {
            $cands += (Join-Path $env:LOCALAPPDATA ('Programs\Python\' + $ver + '\pythonw.exe'))
        }
    }
    foreach ($c in $cands) { if (Test-Path $c) { return $c } }
    $cmd = Get-Command pythonw.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$PyW = Find-PythonW

$ident   = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($ident)).IsInRole(
             [Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Host ("admin: {0}" -f $isAdmin)
if (-not $isAdmin) {
    Write-Host "This needs administrator (it registers a task with highest privileges)."
    exit 1
}

# ------------------------------------------------------------------ remove --
if ($Remove) {
    Write-Host ""
    Write-Host "REMOVING the task and putting the Run key back..."
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
          Write-Host "  task removed" }
    catch { Write-Host "  no task to remove" }

    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }

    if (Test-Path $VbsPath) {
        Set-ItemProperty -Path $RunKey -Name $RunValue `
            -Value ('wscript.exe "{0}"' -f $VbsPath) -Force
        Write-Host ("  Run key restored -> wscript.exe ""{0}""" -f $VbsPath)
        Write-Host "  (this only takes effect at the NEXT logon)"
    } else {
        Write-Host ("  NOTE: {0} is gone, so the Run key was NOT restored." -f $VbsPath)
        Write-Host "  Restore it from $BakFile if you still want the old autostart."
    }
    Write-Host ""
    Write-Host "Done. The controller now starts the old way, unelevated --"
    Write-Host "which means it will NOT see the laptop's EC any more."
    exit 0
}

# ----------------------------------------------------------------- install --
Write-Host ""
Write-Host "INSTALLING"
Write-Host ("  task name : {0}" -f $TaskName)
Write-Host ("  pythonw   : {0}" -f $PyW)
Write-Host ("  script    : {0}" -f $Script)
Write-Host ""

if (-not $PyW -or -not (Test-Path $PyW)) { Write-Host "FAIL: pythonw.exe not found (install Python 3, or put it on PATH)"; exit 1 }
if (-not (Test-Path $Script)) { Write-Host "FAIL: script not found at $Script";        exit 1 }

# --- back up the current Run value before changing anything -----------------
if (-not (Test-Path $BakDir)) {
    New-Item -ItemType Directory -Path $BakDir -Force | Out-Null
}
$cur = (Get-ItemProperty -Path $RunKey -Name $RunValue -ErrorAction SilentlyContinue).$RunValue
& reg.exe export 'HKCU\Software\Microsoft\Windows\CurrentVersion\Run' $BakFile /y | Out-Null
Write-Host ("  backup    : {0}" -f $BakFile)
Write-Host ("  Run value before: {0}" -f $(if ($cur) { $cur } else { '(not set)' }))

# --- (re)create the task ----------------------------------------------------
$user = ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)

$action = New-ScheduledTaskAction -Execute $PyW `
            -Argument ('"{0}"' -f $Script) -WorkingDirectory $WorkDir

# trigger 1: at logon, a little after the desktop settles -- the boot
# animation is doing its own window work during the first ~20 s.
$t1 = New-ScheduledTaskTrigger -AtLogOn -User $user
$t1.Delay = 'PT30S'

# trigger 2: the keep-alive. IgnoreNew means this is a no-op while running.
$t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
        -RepetitionInterval (New-TimeSpan -Minutes 5)

$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive `
               -RunLevel Highest

# AllowStartIfOnBatteries matters: this is a laptop and the cooler is used
# off mains too.  ExecutionTimeLimit of zero = no limit; the default is
# three days, which would silently kill the controller.
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
              -DontStopIfGoingOnBatteries -StartWhenAvailable `
              -MultipleInstances IgnoreNew `
              -ExecutionTimeLimit (New-TimeSpan -Seconds 0)

try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) `
    -Principal $principal -Settings $settings -Description `
    'BRB02 cooler controller. Elevated so it can read the laptop EC.' | Out-Null

# --- read back the task (never trust the write) -----------------------------
$task = Get-ScheduledTask -TaskName $TaskName
$info = Get-ScheduledTaskInfo -TaskName $TaskName
Write-Host ""
Write-Host "READBACK"
Write-Host ("  state       : {0}" -f $task.State)
Write-Host ("  run level   : {0}" -f $task.Principal.RunLevel)
Write-Host ("  triggers    : {0}" -f $task.Triggers.Count)
foreach ($tr in $task.Triggers) {
    $rep = ''
    if ($tr.Repetition -and $tr.Repetition.Interval) { $rep = ' every ' + $tr.Repetition.Interval }
    Write-Host ("     {0}{1}" -f $tr.CimClass.CimClassName, $rep)
}
Write-Host ("  exec time limit: {0}" -f $task.Settings.ExecutionTimeLimit)
Write-Host ("  allow on battery: {0}" -f $task.Settings.DisallowStartIfOnBatteries)
Write-Host ("  instances   : {0}" -f $task.Settings.MultipleInstances)

# --- take the Run entry out, so only one copy runs --------------------------
if ($cur) {
    Remove-ItemProperty -Path $RunKey -Name $RunValue -ErrorAction SilentlyContinue
    $still = (Get-ItemProperty -Path $RunKey -Name $RunValue -ErrorAction SilentlyContinue).$RunValue
    Write-Host ("  Run key '{0}' removed: {1}" -f $RunValue, $(if ($still) { 'NO -- STILL THERE' } else { 'yes' }))
} else {
    Write-Host "  Run key was not set -- nothing to remove"
}

# --- start it now -----------------------------------------------------------
Write-Host ""
Write-Host "STARTING the task now..."
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 8
$info = Get-ScheduledTaskInfo -TaskName $TaskName
$task = Get-ScheduledTask -TaskName $TaskName
$procs = @(Get-CimInstance Win32_Process -Filter "Name='pythonw.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.CommandLine -like '*blkshark-fan.py*' })
Write-Host ("  task state  : {0}" -f $task.State)
Write-Host ("  last result : {0}" -f $info.LastTaskResult)
Write-Host ("  pythonw procs running the controller: {0}" -f $procs.Count)
Write-Host ""
Write-Host "Now check the log:  $Base\blkshark-fan.log"
Write-Host "It must say 'laptop EC: bound ACPI\PNP0C14\...'."
Write-Host "If it says 'laptop EC unavailable', the elevation did not take."
