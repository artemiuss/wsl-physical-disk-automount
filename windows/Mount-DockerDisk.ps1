# Attach one dedicated ext4 disk. Run from elevated Windows PowerShell.
[CmdletBinding(SupportsShouldProcess)]
param([string]$ConfigPath, [switch]$Status)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 leaves $PSScriptRoot empty in parameter defaults when
# a script runs with -File, which is how the scheduled task starts it.
if (!$ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'disk.local.json' }
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$expectedUniqueId = ([string]$config.UniqueId).Trim()
$expectedSerial = ([string]$config.Serial).Trim()
$expectedFsUuid = [string]$config.FsUuid
$expectedMinimumSize = [long]$config.MinimumSize
$expectedMaximumSize = [long]$config.MaximumSize
$distro = [string]$config.Distro
if (!$expectedUniqueId -or !$expectedSerial -or $expectedSerial -eq 'REPLACE_ME' -or
    $expectedUniqueId -eq 'REPLACE_ME' -or $distro -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or
    $expectedFsUuid -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or
    $expectedFsUuid -eq [guid]::Empty.ToString() -or
    $expectedMinimumSize -le 0 -or $expectedMaximumSize -lt $expectedMinimumSize) {
    throw 'Invalid or incomplete disk configuration. Check the README.'
}

$wsl = "$env:SystemRoot\System32\wsl.exe"

# Is the partition already visible inside the WSL VM? Decided on the exit code
# alone, never on the message text: wsl.exe writes UTF-16LE, which PowerShell
# 5.1 decodes as ANSI, so its output arrives NUL-interleaved as
# "a l r e a d y   a t t a c h e d". The previous -match 'already attached'
# check could therefore never succeed, and every repeated run exited 1.
function Test-DiskAttached {
    & $wsl -d $distro -e test -e "/dev/disk/by-uuid/$expectedFsUuid" *> $null
    return ($LASTEXITCODE -eq 0)
}

function Connect-DataDisk {
    if (Test-DiskAttached) {
        Write-Output "Disk $expectedFsUuid is already attached to the WSL VM."
        return
    }

    $matchingDisks = @(
        Get-Disk | Where-Object { $_.UniqueId -eq $expectedUniqueId }
    )

    if ($matchingDisks.Count -ne 1) {
        throw "Expected exactly one data disk with UniqueId $expectedUniqueId."
    }

    $targetDisk = $matchingDisks[0]

    if ($targetDisk.SerialNumber.Trim() -ne $expectedSerial) {
        throw 'Docker disk serial number mismatch.'
    }

    if ($targetDisk.IsBoot -or $targetDisk.IsSystem) {
        throw 'Refusing to attach a boot or system disk.'
    }

    if (
        $targetDisk.Size -lt $expectedMinimumSize -or
        $targetDisk.Size -gt $expectedMaximumSize
    ) {
        throw 'Disk size is outside the configured range.'
    }

    if (-not $PSCmdlet.ShouldProcess("Disk $($targetDisk.Number)", 'Take offline and attach to WSL')) { return }
    if (-not $targetDisk.IsOffline) {
        Set-Disk -Number $targetDisk.Number -IsOffline $true
    }

    $physicalDrive = "\\.\PHYSICALDRIVE$($targetDisk.Number)"

    $mountOutput = & $wsl --mount $physicalDrive --bare 2>&1
    $mountExitCode = $LASTEXITCODE

    if ($mountExitCode -ne 0) {
        # Re-probe instead of parsing the message: the attach may have raced with
        # another run, or wsl.exe may report a failure for an attach that did in
        # fact happen.
        if (Test-DiskAttached) {
            Write-Output "Disk is attached (wsl --mount reported $mountExitCode)."
            return
        }
        throw "wsl --mount failed with exit code ${mountExitCode}: $mountOutput"
    }

    if (-not (Test-DiskAttached)) {
        throw "wsl --mount succeeded but /dev/disk/by-uuid/$expectedFsUuid is absent."
    }

    Write-Output "Attached $physicalDrive to the WSL VM."
}

if ($Status) {
    $attached = Test-DiskAttached
    $verified = $false
    if ($attached) {
        & $wsl -d $distro -u root --exec /usr/local/sbin/data-disk-propagate --check
        $verified = $LASTEXITCODE -eq 0
    }
    [pscustomobject]@{ Distro=$distro; Attached=$attached; MountsVerified=$verified }
    return
}

# A preview validates the configuration without taking the drive offline.
# Require the Linux configuration to agree before changing the disk state.
& $wsl -d $distro -u root --exec /usr/local/sbin/data-disk-propagate --validate $expectedFsUuid
if ($LASTEXITCODE -ne 0) { throw 'WSL configuration check failed.' }
Connect-DataDisk
if (-not $PSCmdlet.ShouldProcess($distro, 'Repair data mounts')) { return }

# An attached SSD can still be missing from a WSL session's mount namespace.
# Run the same repair on every successful attach check.
& $wsl -d $distro -u root --exec /bin/sh -ec '/usr/local/sbin/data-disk-propagate && /usr/local/sbin/data-disk-propagate --check'
if ($LASTEXITCODE -ne 0) {
    throw "Could not verify the WSL data mounts (exit code $LASTEXITCODE)."
}
