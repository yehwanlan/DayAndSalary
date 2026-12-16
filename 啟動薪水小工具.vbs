' ==============================================================================
' Windows 靜默無黑窗啟動腳本
' 雙擊後直接在背景常駐於右下角系統托盤，不殘留黑色命令列視窗
' ==============================================================================

Set objShell = CreateObject("WScript.Shell")
Set objFSO = CreateObject("Scripting.FileSystemObject")

strScriptDir = objFSO.GetParentFolderName(WScript.ScriptFullName)
strPsScript = objFSO.BuildPath(strScriptDir, "tray_salary.ps1")

strCmd = "powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & strPsScript & """"

' 0 代表完全隱藏視窗執行
objShell.Run strCmd, 0, False
