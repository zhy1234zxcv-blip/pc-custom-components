' ===================================================================
'  _run-display-badge.vbs
'
'  Starts the small "1 in / 1 ex / 2 / 0" badge that stream-guard puts on
'  the taskbar while privacy mode is on.  Hidden, non-waiting.
'  ASCII only.
' ===================================================================
Dim sh, here, ps1
Set sh = CreateObject("WScript.Shell")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "display-badge.ps1"

If Not CreateObject("Scripting.FileSystemObject").FileExists(ps1) Then WScript.Quit 1

sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, False
