@echo off
REM ===================================================================
REM  Emergency restore: puts the Windows shell (desktop icons + taskbar)
REM  back to fully visible.
REM
REM  Run this if a boot-intro run was interrupted and left the icons or
REM  the taskbar invisible.
REM
REM  ASCII ONLY -- cmd.exe parses .bat byte-by-byte as GBK.
REM ===================================================================

echo Restoring Windows shell (icons + taskbar) to visible...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0wallpaper-boot.ps1" -RestoreOnly
echo.
echo Done. If icons are still missing, restart explorer:
echo     taskkill /f /im explorer.exe ^& start explorer.exe
echo.
pause
