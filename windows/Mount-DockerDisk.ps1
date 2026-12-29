# Attach the dedicated ext4 disks to WSL and restore their mounts in every
# session. Run from elevated Windows PowerShell 5.1. -Status only reads.
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath,
    [switch]$Status,
    # Every run except -WhatIf and -Status appends here and records its
    # outcome beside it.
    [string]$LogPath,
    # Tests replace wsl.exe with a stand-in.
    [string]$WslExe = "$env:SystemRoot\System32\wsl.exe"
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 leaves $PSScriptRoot empty in the parameter defaults
# of an advanced script started with -File, which is how the task starts it.
if (!$ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'disk.local.json' }
if (!$LogPath) { $LogPath = Join-Path $PSScriptRoot 'Mount-DockerDisk.log' }
$helper = '/usr/local/sbin/data-disk-propagate'
# Importing Storage under -WhatIf would print a preview line for each alias.
# Get-Disk is already a function once Storage is loaded, or in the tests.
if (!(Test-Path Function:\Get-Disk)) {
    $saved = $WhatIfPreference; $WhatIfPreference = $false
    Import-Module Storage -ErrorAction SilentlyContinue
    $WhatIfPreference = $saved
}
$statusPath = [IO.Path]::ChangeExtension($LogPath, '.status.json')
$uuidPattern = '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\z'
# How often to look for the partition after wsl --mount returns. udev can
# create /dev/disk/by-uuid a moment later.
$attachProbes = 10

function Write-Log([string]$Message) {
    Write-Host $Message
    if ($WhatIfPreference) { return }
    try {
        if ([IO.File]::Exists($LogPath) -and (New-Object IO.FileInfo $LogPath).Length -gt 512KB) {
            [IO.File]::Copy($LogPath, "$LogPath.1", $true)
            [IO.File]::Delete($LogPath)
        }
        [IO.File]::AppendAllText($LogPath, ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message) + "`r`n", [Text.Encoding]::UTF8)
    } catch {
        Write-Warning "Could not write $LogPath. $($_.Exception.Message)"
    }
}

# Windows PowerShell 5.1 turns any stderr line from a native command into a
# terminating error under 'Stop' once the stream is redirected. WSL prints
# warnings there, so capture both streams and decide on the exit code alone.
function Invoke-Wsl([string[]]$ArgumentList) {
    if (-not (Test-Path -LiteralPath $WslExe)) { throw "Cannot find $WslExe." }
    $ErrorActionPreference = 'Continue'
    # Never inherit a stale exit code if the process does not start.
    $global:LASTEXITCODE = 9009
    $previous = [Console]::OutputEncoding
    # wsl.exe writes its own messages as UTF-16 unless asked for UTF-8.
    $utf8 = $env:WSL_UTF8
    $env:WSL_UTF8 = '1'
    try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
    try {
        $lines = @(& $WslExe @ArgumentList 2>&1 | ForEach-Object {
            if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        })
        $code = $LASTEXITCODE
    } finally {
        $env:WSL_UTF8 = $utf8
        try { [Console]::OutputEncoding = $previous } catch { }
    }
    [pscustomobject]@{ ExitCode = $code; Output = @($lines | Where-Object { $_ -ne '' }) }
}

function Read-DiskConfig([string]$Path) {
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    # v0.2 used one flat object. A Disks array lists several drives.
    $listed = $raw.PSObject.Properties.Name -contains 'Disks'
    $entries = if ($listed) { @($raw.Disks) } else { @($raw) }
    $disks = @(foreach ($entry in $entries) {
        [pscustomobject]@{
            UniqueId = ([string]$entry.UniqueId).Trim()
            Serial = ([string]$entry.Serial).Trim()
            FsUuid = [string]$entry.FsUuid
            MinimumSize = [long]$entry.MinimumSize
            MaximumSize = [long]$entry.MaximumSize
            MountPoint = [string]$entry.MountPoint
        }
    })
    $distro = [string]$raw.Distro
    $invalid = $distro -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\z' -or $disks.Count -eq 0
    foreach ($disk in $disks) {
        if (($listed -or $disk.MountPoint) -and
            ($disk.MountPoint -cnotmatch '^(/[A-Za-z0-9_.-]+)+\z' -or $disk.MountPoint -match '/\.\.?(/|$)')) {
            $invalid = $true
        }
        if (!$disk.UniqueId -or !$disk.Serial -or $disk.UniqueId -like 'REPLACE_ME*' -or
            $disk.Serial -like 'REPLACE_ME*' -or $disk.FsUuid -cnotmatch $uuidPattern -or
            $disk.FsUuid -eq [guid]::Empty.ToString() -or $disk.MinimumSize -le 0 -or
            $disk.MaximumSize -lt $disk.MinimumSize) { $invalid = $true }
    }
    if (@($disks | ForEach-Object { $_.UniqueId.ToUpperInvariant() } | Select-Object -Unique).Count -ne $disks.Count -or
        @($disks.MountPoint | Select-Object -Unique).Count -ne $disks.Count -or
        @($disks.FsUuid | Select-Object -Unique).Count -ne $disks.Count) { $invalid = $true }
    if ($invalid) { throw 'Invalid or incomplete disk configuration. Check the README.' }
    $layout = @($disks | ForEach-Object {
        if ($_.MountPoint) { "$($_.FsUuid):$($_.MountPoint)" } else { $_.FsUuid }
    }) -join ','
    [pscustomobject]@{ Distro = $distro; Disks = $disks; Layout = $layout }
}

# Is the partition visible inside the WSL VM? Decided on the exit code alone,
# never on the message text.
function Test-DiskAttached($Disk) {
    $probe = Invoke-Wsl @('-d', $distro, '-e', 'test', '-e', "/dev/disk/by-uuid/$($Disk.FsUuid)")
    if ($probe.ExitCode -notin 0,1) { throw "Cannot check the WSL partition (exit code $($probe.ExitCode))." }
    $probe.ExitCode -eq 0
}

# Give udev a moment after wsl --mount returns.
function Wait-DiskAttached($Disk) {
    for ($probe = 1; $probe -le $attachProbes; $probe++) {
        if (Test-DiskAttached $Disk) { return $true }
        if ($probe -lt $attachProbes) { Start-Sleep -Milliseconds 500 }
    }
    $false
}

function Get-TargetDisk($Disk) {
    $matching = @(Get-Disk | Where-Object { ([string]$_.UniqueId).Trim() -eq $Disk.UniqueId })
    if ($matching.Count -ne 1) { throw "Expected exactly one disk with UniqueId $($Disk.UniqueId), found $($matching.Count)." }
    $target = $matching[0]
    if (([string]$target.SerialNumber).Trim() -ne $Disk.Serial) { throw 'Disk serial number mismatch.' }
    if ($target.IsBoot -ne $false -or $target.IsSystem -ne $false) { throw 'Refusing a boot, system or unidentified disk.' }
    if ($null -eq $target.Number -or $target.Number -lt 0) { throw 'Missing physical disk number.' }
    if ($target.Size -lt $Disk.MinimumSize -or $target.Size -gt $Disk.MaximumSize) {
        throw 'Disk size is outside the configured range.'
    }
    $target
}

function Connect-DataDisk($Disk) {
    # Until the checks below pass, a visible UUID may belong to another device.
    $script:identityVerified = $false
    $target = Get-TargetDisk $Disk
    if (Test-DiskAttached $Disk) {
        if (-not $target.IsOffline) { throw 'The UUID is visible in WSL but this Windows disk is online. Check for a duplicate UUID.' }
        $script:identityVerified = $true
        Write-Log "Disk $($Disk.FsUuid) is already attached to the WSL VM."
        return
    }
    if (-not $PSCmdlet.ShouldProcess("Disk $($target.Number)", 'Take offline and attach to WSL')) {
        $script:declined += "attaching disk $($target.Number)"
        return
    }
    # Disk numbers can change. Take the verified object offline and check
    # its identity again before using a physical drive number with wsl.exe.
    if (-not $target.IsOffline) { Set-Disk -InputObject $target -IsOffline $true }
    $current = Get-TargetDisk $Disk
    if (!$current.IsOffline -or $current.Number -ne $target.Number) {
        throw 'Disk changed or remained online. Refusing to attach it.'
    }
    $script:identityVerified = $true
    $physicalDrive = "\\.\PHYSICALDRIVE$($target.Number)"
    $result = Invoke-Wsl @('--mount', $physicalDrive, '--bare')
    if ($result.ExitCode -ne 0) {
        # Re-probe instead of parsing the message. The attach may have raced
        # with another run, or wsl.exe may report a failure for an attach that
        # did in fact happen.
        if (Wait-DiskAttached $Disk) {
            Write-Log "Disk $($Disk.FsUuid) is attached (wsl --mount reported $($result.ExitCode))."
            return
        }
        throw "wsl --mount failed with exit code $($result.ExitCode): $($result.Output -join ' ')"
    }
    if (-not (Wait-DiskAttached $Disk)) {
        throw "wsl --mount succeeded but /dev/disk/by-uuid/$($Disk.FsUuid) is still absent."
    }
    Write-Log "Attached $physicalDrive to the WSL VM."
}

function Save-RunStatus([bool]$Succeeded, [string]$Message) {
    if ($WhatIfPreference) { return }
    try {
        [ordered]@{
            Time = (Get-Date).ToString('o'); Succeeded = $Succeeded; Message = $Message
            Elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
                [Security.Principal.WindowsBuiltInRole]::Administrator)
        } | ConvertTo-Json | ForEach-Object { [IO.File]::WriteAllText($statusPath, $_, [Text.Encoding]::UTF8) }
    } catch {
        Write-Warning "Could not write $statusPath. $($_.Exception.Message)"
    }
}

function Get-StatusReport {
    $checks = New-Object System.Collections.Generic.List[object]
    function Add-Check([string]$Level, [string]$Check, [string]$Detail, [string]$Fix = '') {
        $checks.Add([pscustomobject]@{ Level = $Level; Check = $Check; Detail = $Detail; Fix = $Fix })
    }
    $attached = $true
    $verified = $false
    try {
        $config = Read-DiskConfig $ConfigPath
    } catch {
        Add-Check FAIL Config "$ConfigPath. $($_.Exception.Message)" 'Compare it with examples\disk.example.json'
        return New-Report '' $false $false $false $checks.ToArray()
    }
    $script:distro = $config.Distro
    Add-Check OK Config "$($config.Disks.Count) disk(s) for distro $distro"

    $layout = Invoke-Wsl @('-d', $distro, '-u', 'root', '--exec', $helper, '--validate', $config.Layout)
    if ($layout.ExitCode -ne 0) {
        Add-Check FAIL Layout "The Linux helper could not verify the configured UUIDs and paths" 'Check fstab and the installed helper version'
    }
    foreach ($disk in $config.Disks) {
        $name = "Disk $($disk.FsUuid.Substring(0, 8))"
        if ($disk.MountPoint) { $name += " ($($disk.MountPoint))" }
        try {
            $target = Get-TargetDisk $disk
            $isAttached = Test-DiskAttached $disk
            if ($isAttached -and !$target.IsOffline) { throw 'The UUID is present but the Windows disk is online. Check for a duplicate UUID.' }
        } catch {
            $attached = $false
            Add-Check FAIL $name $_.Exception.Message 'Confirm the disk identity, availability and WSL state'
            continue
        }
        $label = "disk $($target.Number), $($target.FriendlyName)"
        if ($isAttached) {
            Add-Check OK $name "$label is attached to WSL"
        } else {
            $attached = $false
            if ($target.IsOffline) {
                Add-Check FAIL $name "$label is offline in Windows but its partition is missing in WSL" `
                    'Run .\windows\Mount-DockerDisk.ps1 in elevated PowerShell. If the UUID is wrong, check lsblk -f'
            } else {
                Add-Check FAIL $name "$label is online in Windows and not attached to WSL" `
                    'Close programs using it, then run .\windows\Mount-DockerDisk.ps1 in elevated PowerShell'
            }
        }
    }

    $launcher = Join-Path $PSScriptRoot 'Mount-DockerDisk.vbs'
    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        @($_.Actions | Where-Object { ([string]$_.Arguments).IndexOf('Mount-DockerDisk.vbs', [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0
    })
    if (!$tasks.Count) {
        Add-Check WARN Task "No scheduled task runs Mount-DockerDisk.vbs" 'Run .\Install.ps1, or create the task described in the README'
    }
    foreach ($task in $tasks) {
        $taskName = "$($task.TaskPath)$($task.TaskName)"
        $info = $task | Get-ScheduledTaskInfo
        $arguments = [string](@($task.Actions)[0].Arguments)
        if ($arguments.IndexOf($launcher, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            Add-Check WARN Task "$taskName runs another copy. $arguments" 'Keep one copy, or check that copy with its own -Status'
        }
        if ($task.State -eq 'Disabled') {
            Add-Check WARN Task "$taskName is disabled" "Enable-ScheduledTask -TaskPath '$($task.TaskPath)' -TaskName '$($task.TaskName)'"
        } elseif ($task.Principal.RunLevel -ne 'Highest') {
            Add-Check FAIL Task "$taskName does not run with highest privileges" 'Recreate it with highest privileges'
        } elseif ($info.LastTaskResult -eq 0 -or $info.LastTaskResult -eq 267009) {
            Add-Check OK Task "$taskName last ran at $($info.LastRunTime)"
        } elseif ($info.LastTaskResult -eq 267011) {
            Add-Check WARN Task "$taskName has not run yet" "Start-ScheduledTask -TaskPath '$($task.TaskPath)' -TaskName '$($task.TaskName)'"
        } else {
            $code = [long]$info.LastTaskResult
            if ($code -gt 255) { $code = '0x{0:X8}' -f $code }
            Add-Check FAIL Task "$taskName returned $code at $($info.LastRunTime)" `
                "Read $LogPath, or run .\windows\Mount-DockerDisk.ps1 in elevated PowerShell to see the error"
        }
    }
    if (Test-Path -LiteralPath $statusPath) {
        try {
            $last = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($last.Succeeded) { Add-Check OK 'Last run' "Succeeded at $($last.Time)" }
            else { Add-Check FAIL 'Last run' "Failed at $($last.Time). $($last.Message)" "See $LogPath" }
        } catch { Add-Check WARN 'Last run' "Cannot read $statusPath" }
    }
    if (-not (Test-Path -LiteralPath "$env:SystemRoot\System32\vbscript.dll")) {
        Add-Check FAIL VBScript 'VBScript is not installed. The task launcher Mount-DockerDisk.vbs needs it' `
            'Add the VBSCRIPT optional feature in Settings'
    }

    $report = Invoke-Wsl @('-d', $distro, '-u', 'root', '--exec', $helper, '--status')
    $rows = @($report.Output | Where-Object { $_ -match '^(OK|WARN|FAIL)\t' })
    if ($rows.Count) {
        foreach ($row in $rows) {
            $field = $row -split "`t"
            $fix = if ($field.Count -gt 3) { $field[3] } else { '' }
            Add-Check $field[0] "Linux: $($field[1])" $field[2] $fix
        }
        $verified = $attached -and $layout.ExitCode -eq 0 -and $report.ExitCode -eq 0 -and
            @($rows | Where-Object { $_ -match '^OK\tnamespace' }).Count -gt 0 -and
            @($rows | Where-Object { $_ -match '^FAIL\t' }).Count -eq 0
    } elseif ($config.Disks.Count -eq 1 -and $layout.ExitCode -eq 0 -and
              @($report.Output | Where-Object { $_ -like 'usage:*' }).Count) {
        # Only a v0.2 single-disk helper can be verified this way.
        $check = Invoke-Wsl @('-d', $distro, '-u', 'root', '--exec', $helper, '--check')
        $verified = $attached -and $check.ExitCode -eq 0
        if ($verified) { Add-Check OK 'Linux: mounts' 'Mounts are present in this session' }
    }
    if (!$verified) {
        Add-Check FAIL 'Linux: mounts' 'Cannot verify all configured mounts' 'Check attachment, fstab and the installed helper version'
    }
    $healthy = @($checks | Where-Object { $_.Level -eq 'FAIL' }).Count -eq 0
    New-Report $distro $attached $verified $healthy $checks.ToArray()
}

function New-Report($Distro, $Attached, $Verified, $Healthy, $Checks) {
    $report = [pscustomobject]@{
        Distro = $Distro; Attached = $Attached; MountsVerified = $Verified; Healthy = $Healthy; Checks = $Checks
    }
    # Show the summary by default. The checks are printed separately.
    $display = New-Object Management.Automation.PSPropertySet DefaultDisplayPropertySet, ([string[]]@('Distro', 'Attached', 'MountsVerified', 'Healthy'))
    $report | Add-Member MemberSet PSStandardMembers ([Management.Automation.PSMemberInfo[]]@($display))
    $report
}

if ($Status) {
    $report = Get-StatusReport
    foreach ($check in $report.Checks) {
        Write-Host ('{0,-4} {1}: {2}' -f $check.Level, $check.Check, $check.Detail)
        if ($check.Fix) { Write-Host "     Fix: $($check.Fix)" }
    }
    Write-Host ('Healthy: {0}. Attached: {1}. MountsVerified: {2}.' -f $report.Healthy, $report.Attached, $report.MountsVerified)
    $report
    if (-not $report.Healthy) { exit 1 }
    return
}

try {
    $config = Read-DiskConfig $ConfigPath
    $distro = $config.Distro
    Write-Log "Checking $($config.Disks.Count) disk(s) for $distro."
    # A preview validates the configuration without taking a drive offline.
    # Require the Linux configuration to agree before changing disk states.
    $result = Invoke-Wsl @('-d', $distro, '-u', 'root', '--exec', $helper, '--validate', $config.Layout)
    $result.Output | ForEach-Object { Write-Log $_ }
    if ($result.ExitCode -ne 0) { throw "WSL configuration check failed (exit code $($result.ExitCode))." }

    # One missing drive must not keep the others from being connected.
    $problems = @()
    $script:declined = @()
    $safeToRepair = $true
    foreach ($disk in $config.Disks) {
        try { Connect-DataDisk $disk }
        catch {
            $problems += "Disk $($disk.FsUuid): $($_.Exception.Message)"
            Write-Log "Disk $($disk.FsUuid) was not attached. $($_.Exception.Message)"
            # Repair visits every visible UUID. Do not include a device that
            # has not passed its identity checks while its UUID is visible.
            # Later failures concern the verified disk itself.
            if (-not $script:identityVerified) {
                try { if (Test-DiskAttached $disk) { $safeToRepair = $false } }
                catch { $safeToRepair = $false }
            }
        }
    }
    if ($safeToRepair) {
        if ($PSCmdlet.ShouldProcess($distro, 'Repair data mounts')) {
            # An attached disk can still be missing from a session's mount
            # namespace. Run the same repair on every successful attach check.
            $result = Invoke-Wsl @('-d', $distro, '-u', 'root', '--exec', '/bin/sh', '-ec', "$helper && $helper --check")
            $result.Output | ForEach-Object { Write-Log $_ }
            if ($result.ExitCode -ne 0) { $problems += "Could not verify the WSL data mounts (exit code $($result.ExitCode))." }
        } else {
            $script:declined += 'repairing the mounts'
        }
    }
    if ($problems.Count) { throw ($problems -join ' ') }
    if ($script:declined.Count -and -not $WhatIfPreference) {
        $message = "Not verified. Declined at the confirmation prompt: $($script:declined -join ', ')."
        Write-Log $message
        Save-RunStatus $false $message
        return
    }
    Save-RunStatus $true 'Disks attached and mounts verified.'
} catch {
    Write-Log "FAILED: $($_.Exception.Message)"
    Save-RunStatus $false $_.Exception.Message
    throw
}
