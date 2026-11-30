' ===================================================================
'  _run-toggle-guard.vbs
'
'  One-shot toggle for the privacy guard (used by the tray icon and by
'  toggle-guard.ps1 itself).  Does not wait: the toggle script exits fast.
'  ASCII only.
' ===================================================================
Dim sh, here, ps1
Set sh = CreateObject("WScript.Shell")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps1  = here & "toggle-guard.ps1"

If Not CreateObject("Scripting.FileSystemObject").FileExists(ps1) Then WScript.Quit 1

sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, False
