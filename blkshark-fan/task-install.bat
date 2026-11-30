@echo off
REM ===================================================================
REM  Install / remove the BlksharkFan scheduled task.
REM
REM  WHY A TASK: the controller reads the laptop's embedded controller
REM  (temperature / fan rpm / duty), which needs administrator, and a
REM  task with "run with highest privileges" starts elevated without a
REM  UAC prompt.  The task also removes the old HKCU Run entry so only
REM  one controller ever runs.
REM
REM  Usage:
REM      task-install.bat           install (or repair)
REM      task-install.bat remove    undo (task removed, Run key restored)
REM
REM  ASCII ONLY.
REM ===================================================================
setlocal
set "PS1=%~dp0blkshark-fan-task.ps1"

if not exist "%PS1%" (
    echo blkshark-fan-task.ps1 not found next to this file.
    pause
    exit /b 1
)

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator rights...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%1' -Verb RunAs"
    exit /b
)

if /i "%~1"=="remove" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -Remove
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
)

echo.
pause
exit /b
