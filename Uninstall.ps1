[CmdletBinding(SupportsShouldProcess)]
param()
& (Join-Path $PSScriptRoot 'Install.ps1') -Remove @PSBoundParameters
