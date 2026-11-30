@echo off
REM ===================================================================
REM  Disable the vendor autostart of "Black Shark Equipment Box".
REM
REM  WHY: it pops a full window at logon, which ruins the boot animation.
REM  Its autostart lives in an HKLM Run key (32-bit view), so it cannot
REM  be changed without administrator rights.
REM
REM  WHAT THIS DOES
REM    * backs the whole Run key up next to this file (backup\*.reg)
REM    * deletes the "BlackSharkEquipmentBox" value
REM    * LEAVES "Brb02Service" alone -- that is the cooler service
REM      (fan control / temperature reading) and must keep running
REM
REM  TO UNDO: double-click the .reg backup this script writes.
REM
REM  ASCII ONLY -- cmd.exe parses .bat byte-by-byte as GBK.
REM ===================================================================

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator rights...
    powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath '%~f0'"
    exit /b
)

set "RUNKEY=HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"
set "BACKUPDIR=%~dp0backup"
set "BACKUP=%BACKUPDIR%\BlackShark-Run-backup.reg"

if not exist "%BACKUPDIR%" mkdir "%BACKUPDIR%"

echo.
echo === Backing up HKLM Run key ===
reg export "%RUNKEY%" "%BACKUP%" /y
if errorlevel 1 (
    echo FAILED to export backup -- aborting so nothing is lost.
    pause
    exit /b 1
)
echo Saved: %BACKUP%
echo.

echo === Current values ===
reg query "%RUNKEY%" /v BlackSharkEquipmentBox
echo.

echo === Deleting BlackSharkEquipmentBox auto-start ===
reg delete "%RUNKEY%" /v BlackSharkEquipmentBox /f
echo.

echo === Verify ===
reg query "%RUNKEY%" /v BlackSharkEquipmentBox 2>nul
if errorlevel 1 (
    echo OK - BlackSharkEquipmentBox is no longer in the Run key.
) else (
    echo WARNING - it is still there.
)
echo.
echo Brb02Service was NOT touched (still present below, if it was before):
reg query "%RUNKEY%" /v Brb02Service 2>nul
echo.
echo Done. To undo, double-click: %BACKUP%
pause
