' ===================================================================
'  _run-delta-eq.vbs
'
'  Starts delta-eq.ps1 (Voicemeeter A1 EQ watcher) with no console window.
'  Waits, so the scheduled task instance lives as long as the watcher and
'  "IgnoreNew" prevents a second copy.
'  ASCII only.
' ===================================================================
Dim sh, fso, here, ps1
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "delta-eq.ps1"

If Not fso.FileExists(ps1) Then WScript.Quit 1

sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, True
