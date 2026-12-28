$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
try {
    & "$root\windows\Mount-DockerDisk.ps1" -ConfigPath "$root\examples\disk.example.json" -WhatIf
    throw 'Example configuration unexpectedly accepted'
} catch {
    if ($_.Exception.Message -notlike 'Invalid or incomplete disk*') { throw }
}
'Placeholder rejection passed'
