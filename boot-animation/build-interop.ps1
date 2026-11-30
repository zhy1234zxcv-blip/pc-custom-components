# build-interop.ps1 - rebuild wb-interop.dll from the C# embedded in wallpaper-boot.ps1.
#
# Why a precompiled DLL at all: Add-Type compiles the C# with csc at runtime, and
# on this machine that took 0.7-12 s depending on boot-time load -- all of it on
# the critical path before the black curtain can appear.  Loading the assembly
# takes ~15 ms.  The fallback in the script still compiles the same source when
# the DLL is missing or stale.
#
# Run it after editing the Add-Type block in wallpaper-boot.ps1.
# ASCII only.
$ErrorActionPreference = 'Stop'
$ps1 = Join-Path $PSScriptRoot 'wallpaper-boot.ps1'
$dll = Join-Path $PSScriptRoot 'wb-interop.dll'
$cs  = Join-Path $env:TEMP 'wb-interop.cs'

$src = [System.IO.File]::ReadAllText($ps1)
$m = [regex]::Match($src, 'Add-Type @"\r?\n(?<cs>.*?)\r?\n"@', 'Singleline')
if (-not $m.Success) { throw 'could not find the Add-Type C# block in wallpaper-boot.ps1' }

[System.IO.File]::WriteAllText($cs, $m.Groups['cs'].Value, [System.Text.Encoding]::ASCII)
if (Test-Path $dll) { Remove-Item $dll -Force }
Add-Type -Path $cs -OutputAssembly $dll -OutputType Library
Write-Host ("built {0} ({1:N0} bytes)" -f $dll, (Get-Item $dll).Length)
