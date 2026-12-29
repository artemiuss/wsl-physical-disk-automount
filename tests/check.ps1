$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
try {
    & "$root\windows\Mount-DockerDisk.ps1" -ConfigPath "$root\examples\disk.example.json" -WhatIf
    throw 'Example configuration unexpectedly accepted'
} catch {
    if ($_.Exception.Message -notlike 'Invalid or incomplete disk*') { throw }
}
'Placeholder rejection passed'
function Get-ScheduledTask {}
function Get-Disk {
    [pscustomobject]@{ Number=42; IsSystem=$false; IsBoot=$false; FriendlyName='Mock SSD'; Size=10000; SerialNumber='Fixture'; UniqueId='Fixture' }
}
$installer = Join-Path $root 'Install.ps1'
& $installer -DiskNumber 42 -FsUuid '11111111-1111-1111-1111-111111111111' -WhatIf
try { & $installer -DiskNumber 44 -FsUuid 'invalid' -WhatIf; throw 'Unknown disk accepted' }
catch { if ($_.Exception.Message -notlike 'Select one eligible*') { throw } }
try { & $installer -DiskNumber 42 -FsUuid 'invalid' -WhatIf; throw 'Invalid UUID accepted' }
catch { if ($_.Exception.Message -notlike 'Invalid filesystem UUID*') { throw } }

# The scheduled task starts the script with -File and no arguments. Windows
# PowerShell 5.1 leaves $PSScriptRoot empty in the parameter defaults of an
# advanced script started that way.
$output = & {
    $ErrorActionPreference = 'Continue'
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$root\windows\Mount-DockerDisk.ps1" -WhatIf 2>&1 | Out-String
}
$flat = $output -replace '\s', ''
if ($flat -match 'Cannotbindargument' -or $flat -notmatch 'windows\\disk\.local\.json') { throw "Default configuration path failed: $output" }
'Default configuration path passed'
