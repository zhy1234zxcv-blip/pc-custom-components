' ===================================================================
'  voicemeeter-silent.vbs
'
'  Launches voicemeeter-silent.ps1 with NO console window.
'  wscript.exe is a GUI-subsystem host, so nothing flashes on screen --
'  which would defeat the entire point of suppressing a popup.
'
'  Registered under HKCU ...\CurrentVersion\Run as "VoicemeeterSilent".
'  It only ever MINIMISES; it never starts Voicemeeter.
'
'  ASCII ONLY.
' ===================================================================

Dim sh, fso, here, ps1
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "voicemeeter-silent.ps1"

If Not fso.FileExists(ps1) Then
    WScript.Quit 1
End If

' 0 = hidden window, False = do not wait
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
