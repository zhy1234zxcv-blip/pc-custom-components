$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$vbs  = Join-Path $root '_run-stream-guard.vbs'
$hb   = Join-Path $root 'guard-heartbeat.txt'
$me = $PID

$procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
         Where-Object { $_.ProcessId -ne $me -and $_.CommandLine -match 'stream-guard\.ps1' }

if ($procs) {
    foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Remove-Item $hb -Force -ErrorAction SilentlyContinue
} else {
    if (Test-Path $vbs) { Start-Process wscript.exe -ArgumentList ('"' + $vbs + '"') -WindowStyle Hidden }
}