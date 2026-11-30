# build-cover.ps1 - rebuild boot-cover.exe from boot-cover.cs.
#
# boot-cover.exe is the fast native cover started by wallpaper-boot-launch.vbs.
# It draws one topmost black window per monitor in ~50-150 ms, then starts
# wallpaper-boot.ps1 and stays as the backdrop until the script signals
# Local\BootCoverStop.
#
# ASCII only.
$ErrorActionPreference = 'Stop'
$cs  = Join-Path $PSScriptRoot 'boot-cover.cs'
$exe = Join-Path $PSScriptRoot 'boot-cover.exe'

if (Test-Path $exe) { Remove-Item $exe -Force }
Add-Type -Path $cs -OutputAssembly $exe -OutputType WindowsApplication `
         -ReferencedAssemblies System.Windows.Forms, System.Drawing
Write-Host ("built {0} ({1:N0} bytes)" -f $exe, (Get-Item $exe).Length)
