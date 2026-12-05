Option Explicit

Dim shell, args, i, command, exitCode
Set shell = CreateObject("WScript.Shell")

args = ""
For i = 0 To WScript.Arguments.Count - 1
    args = args & " " & WScript.Arguments(i)
Next

command = """C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass " & _
    "-File ""C:\ProgramData\CodexAutoShutdown\AutoShutdown.ps1""" & args

exitCode = shell.Run(command, 0, True)
WScript.Quit exitCode
