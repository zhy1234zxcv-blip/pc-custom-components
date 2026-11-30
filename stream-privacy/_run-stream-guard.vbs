' ===================================================================
'  _run-stream-guard.vbs
'
'  Starts stream-guard.ps1 with no console window.
'  The third argument is True (wait), so the task instance stays alive as
'  long as the guard does; "IgnoreNew" on the task then prevents duplicates.
'  ASCII only.
' ===================================================================
Dim sh, fso, here, ps1
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "stream-guard.ps1"

If Not fso.FileExists(ps1) Then WScript.Quit 1

sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, True
