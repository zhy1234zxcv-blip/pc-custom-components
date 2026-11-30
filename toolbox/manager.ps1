# manager.ps1 - one menu for the components in this repo.
#
# Nothing here is hard-coded to a folder name: sub-folders are discovered by the
# files they contain, so the repo can be unzipped anywhere (as long as the
# folder layout stays the same).
#
# ASCII note: this file contains Chinese UI text and must be saved as UTF-8
# WITH BOM, otherwise PowerShell 5.1 reads it as ANSI and the text turns to
# mojibake (the parser itself survives, the labels do not).
$ErrorActionPreference = 'Continue'
$base = Split-Path $PSScriptRoot -Parent

function Find-Dir([string]$marker) {
    return (Get-ChildItem $base -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path (Join-Path $_.FullName $marker) } |
            Select-Object -First 1)
}

$privDir   = Find-Dir 'stream-guard.ps1'
$bootDir   = Find-Dir 'wallpaper-boot.ps1'
$rescueDir = Find-Dir 'rescue.ps1'

function Show-Status {
    Write-Host ''
    Write-Host '==== status ====' -ForegroundColor Cyan
    Add-Type -AssemblyName System.Windows.Forms
    foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
        Write-Host ('  screen   : {0} {1}x{2} primary={3}' -f $s.DeviceName, $s.Bounds.Width, $s.Bounds.Height, $s.Primary)
    }
    $hb = Join-Path $privDir.FullName 'guard-heartbeat.txt'
    if (Test-Path $hb) {
        $age = [int]((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds
        $state = if ($age -lt 30) { 'RUNNING' } else { "stale ($age s)" }
        Write-Host ('  privacy  : ' + $state)
    } else {
        Write-Host '  privacy  : no heartbeat (guard not running)'
    }
    foreach ($n in 'WallpaperBootIntro', 'DSH-StreamGuard', 'DSH-EscRescue', 'DSH-PrivacyTray') {
        $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
        Write-Host ('  task {0,-20}: {1}' -f $n, $(if ($t) { $t.State } else { 'missing' }))
    }
    $log = Join-Path $privDir.FullName 'stream-guard.log'
    if (Test-Path $log) {
        Write-Host '  --- last stream-guard lines ---'
        Get-Content $log -Tail 5 -Encoding UTF8 | ForEach-Object { Write-Host ('    ' + $_) }
    }
}

function Toggle-Privacy {
    $vbs = Join-Path $privDir.FullName '_run-toggle-guard.vbs'
    if (Test-Path $vbs) {
        Write-Host 'toggling privacy guard...' -ForegroundColor Yellow
        Start-Process wscript.exe -ArgumentList ('"' + $vbs + '"') -WindowStyle Hidden
    } else {
        Write-Host 'toggle launcher not found' -ForegroundColor Red
    }
}

function Start-Rescue {
    if (-not $rescueDir) { return }
    $ps1 = Join-Path $rescueDir.FullName 'rescue.ps1'
    Write-Host 'running rescue (will ask for admin)...' -ForegroundColor Yellow
    Start-Process powershell -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $ps1)
}

function Restore-Shell {
    if (-not $bootDir) { return }
    $ps1 = Join-Path $bootDir.FullName 'wallpaper-boot.ps1'
    Write-Host 'restoring Windows shell (icons/taskbar)...' -ForegroundColor Yellow
    & powershell -NoProfile -ExecutionPolicy Bypass -File $ps1 -RestoreOnly
}

while ($true) {
    Write-Host ''
    Write-Host '======== DSH toolbox ========' -ForegroundColor Green
    Write-Host ' 1. 隐私保护 开/关'
    Write-Host ' 2. 紧急恢复（黑屏 / 没声音）'
    Write-Host ' 3. 恢复 Windows 外壳（图标/任务栏）'
    Write-Host ' 4. 状态'
    Write-Host ' 5. 打开组件目录'
    Write-Host ' 0. 退出'
    $c = Read-Host 'choose'
    switch ($c) {
        '1' { Toggle-Privacy }
        '2' { Start-Rescue }
        '3' { Restore-Shell }
        '4' { Show-Status }
        '5' { Start-Process explorer.exe $base }
        '0' { break }
        default { Write-Host 'invalid' -ForegroundColor Red }
    }
    if ($c -eq '0') { break }
}
