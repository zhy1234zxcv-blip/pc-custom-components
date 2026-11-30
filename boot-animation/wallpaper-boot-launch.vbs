' ===================================================================
'  wallpaper-boot-launch.vbs
'
'  Boot-time entry point.  Starts the FAST black cover first, and only
'  then lets the PowerShell orchestrator start behind it.
'
'  WHY THE COVER GOES FIRST
'    A cold powershell.exe takes ~1.1 s on this machine, and the WinForms
'    curtain inside wallpaper-boot.ps1 needs another ~0.35 s.  If the
'    logon task fires late, the desktop is visible for 1.4-1.9 s -- the
'    "the black screen sometimes does not cover the desktop" bug.
'    boot-cover.exe is a tiny native exe: it covers every monitor in
'    ~50-150 ms, launches the script, and stays as the black backdrop
'    until the script signals Local\BootCoverStop (or it exits).
'
'  FALLBACKS
'    - no boot-cover.exe        -> run PowerShell directly (old behaviour)
'    - no wallpaper-boot.ps1    -> message box, exit 1
'
'  Put a shortcut to THIS file in the Startup folder, or point a
'  scheduled task at wscript.exe with this file as the argument.
'
'  ASCII ONLY (wscript reads this as ANSI; keep it 7-bit).
' ===================================================================

Dim sh, fso, here, ps1, cover
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here  = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1   = here & "wallpaper-boot.ps1"
cover = here & "boot-cover.exe"

If Not fso.FileExists(ps1) Then
    MsgBox "wallpaper-boot.ps1 not found next to this launcher:" & vbCrLf & ps1, 16, "wallpaper-boot"
    WScript.Quit 1
End If

If fso.FileExists(cover) Then
    ' 0 = hidden window, False = do not wait.
    ' --wait is a hard safety cap: the cover can never stay on screen forever.
    sh.Run """" & cover & """ --ps1 """ & ps1 & """ --wait 300000", 0, False
Else
    sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
End If
