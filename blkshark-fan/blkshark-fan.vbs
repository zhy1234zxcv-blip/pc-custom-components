' ===================================================================
'  blkshark-fan.vbs
'
'  Starts blkshark-fan.py with NO console window, at logon.
'  Normally the controller is started by the BlksharkFan scheduled task
'  (elevated, so it can read the laptop EC); this launcher exists for the
'  unelevated fallback and for manual testing.
'
'  ASCII ONLY.
' ===================================================================
Dim sh, fso, here, py, pyw
Set sh  = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

here = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
py   = here & "blkshark-fan.py"

If Not fso.FileExists(py) Then
    WScript.Quit 1
End If

' Prefer pythonw.exe: no console window at all, and nothing to flash.
pyw = sh.ExpandEnvironmentStrings("%LOCALAPPDATA%") & _
      "\Programs\Python\Python313\pythonw.exe"
If Not fso.FileExists(pyw) Then
    pyw = sh.ExpandEnvironmentStrings("%LOCALAPPDATA%") & _
          "\Programs\Python\Python312\pythonw.exe"
End If
If Not fso.FileExists(pyw) Then
    pyw = "pythonw.exe"
End If

' 0 = hidden window, False = do not wait
sh.Run """" & pyw & """ """ & py & """", 0, False
