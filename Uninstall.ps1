[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskName,
    [string]$TaskPath,
    [string]$ConfigPath,
    [string]$WslExe
)
& (Join-Path $PSScriptRoot 'Install.ps1') -Remove @PSBoundParameters
