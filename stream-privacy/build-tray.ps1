# build-tray.ps1 - rebuild dsh-privacy-tray.exe from privacy-tray.cs.
#
# The tray icon reads stream-guard's heartbeat file (guard-heartbeat.txt) to
# decide ON/OFF, and its menu item runs _run-toggle-guard.vbs.
#
# ASCII only.
$ErrorActionPreference = 'Stop'
$cs  = Join-Path $PSScriptRoot 'privacy-tray.cs'
$exe = Join-Path $PSScriptRoot 'dsh-privacy-tray.exe'

# privacy-tray.cs contains Chinese menu text; make sure it is UTF-8 WITH BOM so
# csc reads it correctly (without BOM, csc uses the ANSI code page).
$txt = [System.IO.File]::ReadAllText($cs, [System.Text.Encoding]::UTF8)
[System.IO.File]::WriteAllText($cs, $txt, (New-Object System.Text.UTF8Encoding($true)))

if (Test-Path $exe) { Remove-Item $exe -Force }
Add-Type -Path $cs -OutputAssembly $exe -OutputType WindowsApplication `
         -ReferencedAssemblies System.Windows.Forms, System.Drawing
Write-Host ("built {0} ({1:N0} bytes)" -f $exe, (Get-Item $exe).Length)
