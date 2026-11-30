@echo off
REM ===================================================================
REM  Cooler resonance sweep -- takes the controller off the fan, walks
REM  the fan up step by step, asks which speeds buzz, then puts the
REM  controller back.
REM
REM  The controller MUST be off during the sweep, otherwise every speed
REM  this sets would be overwritten a second later by the control loop.
REM  "off" is the same marker file the desktop switch uses, so the
REM  5-minute keep-alive cannot bring the controller back mid-sweep.
REM
REM  Answer for each step:
REM      y = this speed buzzes / is unpleasant
REM      n = fine
REM      s = skip
REM      q = quit
REM
REM  ASCII ONLY.
REM ===================================================================
setlocal
set "HERE=%~dp0"
set "TASK=BlksharkFan"
set "FLAG=%HERE%blkshark-fan.off"
set "PYEXE="

for %%p in (
    "%LOCALAPPDATA%\Programs\Python\Python313\python.exe"
    "%LOCALAPPDATA%\Programs\Python\Python312\python.exe"
    "%LOCALAPPDATA%\Programs\Python\Python311\python.exe"
) do if not defined PYEXE if exist %%~p set "PYEXE=%%~p"

if not defined PYEXE for /f "delims=" %%i in ('where python.exe 2^>nul') do if not defined PYEXE set "PYEXE=%%i"

if not defined PYEXE (
    echo python.exe not found. Install Python 3 or add it to PATH.
    pause
    exit /b 1
)
if not exist "%HERE%blkshark-sweep.py" (
    echo blkshark-sweep.py not found next to this file.
    pause
    exit /b 1
)

title Cooler resonance sweep

echo.
echo   Taking the controller off the fan for the sweep...
powershell -NoProfile -Command "Stop-ScheduledTask -TaskName '%TASK%' -ErrorAction SilentlyContinue; New-Item -ItemType File -Path '%FLAG%' -Force | Out-Null; Start-Sleep -Seconds 2; Write-Host ('   task state : ' + (Get-ScheduledTask '%TASK%').State); Write-Host ('   off-marker : ' + (Test-Path '%FLAG%'))"
echo.

"%PYEXE%" -u "%HERE%blkshark-sweep.py"

echo.
echo   Putting the controller back...
powershell -NoProfile -Command "Remove-Item '%FLAG%' -Force -ErrorAction SilentlyContinue; Start-ScheduledTask -TaskName '%TASK%'; Start-Sleep -Seconds 6; Write-Host ('   task state : ' + (Get-ScheduledTask '%TASK%').State); Write-Host ('   off-marker : ' + (Test-Path '%FLAG%'))"

echo.
echo   Done.  Copy the "buzzes" number list out of the output above.
echo.
pause
exit /b 0
