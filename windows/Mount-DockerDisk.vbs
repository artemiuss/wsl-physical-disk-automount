' Run Mount-DockerDisk.ps1 with no visible window.
'
' Task Scheduler cannot do this by itself: an Exec action pointing at
' powershell.exe always gets a console host, and -WindowStyle Hidden still
' flashes it. wscript.exe is a GUI-subsystem host, so it has no console of its
' own, and Run(..., 0, True) starts PowerShell hidden and waits for it.
' The child's exit code is propagated so the task's LastTaskResult stays
' meaningful.
Option Explicit
Dim shell, command, rc
Dim scriptPath, fso
Set fso = CreateObject("Scripting.FileSystemObject")
scriptPath = fso.BuildPath(fso.GetParentFolderName(WScript.ScriptFullName), "Mount-DockerDisk.ps1")
Set shell = CreateObject("WScript.Shell")
command = "powershell.exe -NoLogo -NoProfile -NonInteractive " & _
          "-ExecutionPolicy Bypass -File " & _
          Chr(34) & scriptPath & Chr(34)
rc = shell.Run(command, 0, True)
WScript.Quit rc
