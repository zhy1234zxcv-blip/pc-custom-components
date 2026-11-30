' ===================================================================
'  _run-privacy-tray.vbs
'
'  Starts the tray icon (dsh-privacy-tray.exe, built from privacy-tray.cs).
'  Hidden, non-waiting.
'  ASCII only.
' ===================================================================
Dim sh, fso, here, exe
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
exe  = here & "dsh-privacy-tray.exe"

If fso.FileExists(exe) Then
    sh.Run """" & exe & """", 0, False
Else
    ' Fallback: run the Python source directly (needs pystray + Pillow).
    sh.Run "pythonw.exe """ & here & "privacy-tray.py""", 0, False
End If
