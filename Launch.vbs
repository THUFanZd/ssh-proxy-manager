Option Explicit

Dim shell, files, folder, powerShell, scriptPath, command, selfTest, exitCode
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
folder = files.GetParentFolderName(WScript.ScriptFullName)
powerShell = shell.ExpandEnvironmentStrings("%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe")
scriptPath = files.BuildPath(folder, "ProxyManager.ps1")
command = Quote(powerShell) & " -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File " & Quote(scriptPath)

selfTest = False
If WScript.Arguments.Count = 1 Then
    selfTest = (WScript.Arguments(0) = "--self-test")
End If
If selfTest Then command = command & " -SelfTest"

' Hide the PowerShell console before it starts. WPF displays its own window.
exitCode = shell.Run(command, 0, True)
If exitCode <> 0 And Not selfTest Then
    MsgBox "SSH Proxy Manager could not start. Open Launch.cmd to see the error.", vbExclamation, "SSH Proxy Manager"
End If
WScript.Quit exitCode

Function Quote(value)
    Quote = Chr(34) & value & Chr(34)
End Function
