' ===================================================================
'  _run-mode-sync.vbs
'
'  Starts mode-sync.ps1 (power-mode -> cooler quiet flag) with no console.
'  Waits, so the scheduled task instance lives with the watcher.
'  ASCII only.
' ===================================================================
Dim sh, fso, here, ps1
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "mode-sync.ps1"

If Not fso.FileExists(ps1) Then WScript.Quit 1

sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, True
