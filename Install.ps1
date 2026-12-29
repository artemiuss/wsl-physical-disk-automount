#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess, ConfirmImpact='High')]
param(
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$Distro = 'Ubuntu',
    [ValidateRange(0,2147483647)][int[]]$DiskNumber,
    [string[]]$FsUuid,
    # Defaults to /data for the first disk, then /data2, /data3 and so on.
    [string[]]$MountPoint,
    [switch]$Remove,
    # Use another task name, task folder or configuration file for tests.
    [string]$TaskName = 'WSL physical disk automount',
    [ValidatePattern('^\\(.+\\)?\z')][string]$TaskPath = '\',
    [string]$ConfigPath,
    [string]$WslExe = "$env:SystemRoot\System32\wsl.exe"
)
$ErrorActionPreference = 'Stop'
# $PSScriptRoot is empty in parameter defaults when this runs with -File.
if (!$ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'windows\disk.local.json' }
$folder = Join-Path $PSScriptRoot 'windows'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$arguments = '//B //Nologo "{0}"' -f (Join-Path $folder 'Mount-DockerDisk.vbs')
$uuidPattern = '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\z'
$task = Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue

# Windows PowerShell 5.1 turns stderr lines into terminating errors under
# 'Stop'. Capture both streams and decide on the exit code alone.
function Invoke-Wsl([string[]]$ArgumentList) {
    if (-not (Test-Path -LiteralPath $WslExe)) { throw "Cannot find $WslExe." }
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 9009
    # wsl.exe writes its own messages as UTF-16 unless asked for UTF-8. Leave
    # the caller's environment as it was.
    $utf8 = $env:WSL_UTF8
    $env:WSL_UTF8 = '1'
    try {
        $lines = @(& $WslExe @ArgumentList 2>&1 | ForEach-Object {
            if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        })
        $code = $LASTEXITCODE
    } finally {
        $env:WSL_UTF8 = $utf8
    }
    [pscustomobject]@{ ExitCode = $code; Output = @($lines | Where-Object { $_ -ne '' }) }
}
function Invoke-Setup([string[]]$Arguments) {
    $result = Invoke-Wsl (@('-d', $Distro, '-u', 'root', '--cd', $PSScriptRoot, '--exec', '/bin/sh', 'linux/setup.sh') + $Arguments)
    $result.Output | ForEach-Object { Write-Host $_ }
    if ($result.ExitCode -ne 0) { throw "Linux setup failed ($($Arguments -join ' '))." }
}
function Assert-Administrator {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run as administrator using the distro owner account.'
    }
}

if ($Remove) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $Distro = $config.Distro
    $entries = if ($config.PSObject.Properties.Name -contains 'Disks') { @($config.Disks) } else { @($config) }
    $uuids = @($entries | ForEach-Object { [string]$_.FsUuid })
    if (!$task -or @($task.Actions).Count -ne 1 -or $task.Actions.Arguments -ne $arguments -or $task.State -eq 'Running') {
        throw 'Check the existing task and wait for any running check to finish.'
    }
    if ($Distro -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*\z' -or !$uuids.Count -or
        @($uuids | Where-Object { $_ -cnotmatch $uuidPattern }).Count) {
        throw 'Check the distro name and UUIDs in disk.local.json.'
    }
    if ($PSCmdlet.ShouldProcess($Distro, 'Remove the managed task, service and local configuration')) {
        Assert-Administrator
        $wasEnabled = $task.State -ne 'Disabled'
        Disable-ScheduledTask -InputObject $task | Out-Null
        try { Invoke-Setup @('remove', ($uuids -join ',')) }
        catch { if ($wasEnabled) { Enable-ScheduledTask -InputObject $task | Out-Null }; throw }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
        Remove-Item -LiteralPath $ConfigPath
    } elseif ($WhatIfPreference) {
        Invoke-Setup @('--dry-run', 'remove', ($uuids -join ','))
    }
    return
}

if ($task -or (Test-Path -LiteralPath $ConfigPath)) { throw 'Existing installation or configuration found.' }
# Importing Storage under -WhatIf would print a preview line for each alias.
# Get-Disk is already a function once Storage is loaded, or in the tests.
if (!(Test-Path Function:\Get-Disk)) {
    $saved = $WhatIfPreference; $WhatIfPreference = $false
    Import-Module Storage -ErrorAction SilentlyContinue
    $WhatIfPreference = $saved
}
$available = @(Get-Disk | Where-Object { $_.IsSystem -eq $false -and $_.IsBoot -eq $false -and
    ([string]$_.UniqueId).Trim() -and ([string]$_.SerialNumber).Trim() -and $_.Size -gt 0 })
if (!$available.Count) { throw 'No eligible data disks found.' }
if (!$PSBoundParameters.ContainsKey('DiskNumber')) {
    $available | Format-Table Number,FriendlyName,SerialNumber,Size,IsOffline | Out-Host
    $choice = Read-Host 'Number of the dedicated ext4 disk. Separate several with commas'
    if ($choice -notmatch '^\s*\d+(\s*,\s*\d+)*\s*$') { throw 'A disk number is required.' }
    $DiskNumber = @($choice -split ',' | ForEach-Object { [int]$_.Trim() })
}
if (@($DiskNumber | Select-Object -Unique).Count -ne $DiskNumber.Count) { throw 'Select each disk once.' }
$disks = @(foreach ($number in $DiskNumber) {
    $candidates = @($available | Where-Object Number -eq $number)
    if ($candidates.Count -ne 1) { throw 'Select one eligible disk.' }
    $id = $candidates[0].UniqueId.Trim()
    if (@($available | Where-Object { $_.UniqueId.Trim() -eq $id }).Count -ne 1) {
        throw "Disk $number does not have a unique identifier."
    }
    $candidates[0]
})
if ($PSBoundParameters.ContainsKey('FsUuid') -and $FsUuid.Count -ne $disks.Count) {
    throw 'Give one filesystem UUID per disk.'
}
$uuids = @(for ($i = 0; $i -lt $disks.Count; $i++) {
    $value = if ($FsUuid -and $i -lt $FsUuid.Count) { $FsUuid[$i] } else { '' }
    if (!$value) { $value = Read-Host "Filesystem UUID from lsblk -f for disk $($disks[$i].Number)" }
    $value = $value.Trim().ToLowerInvariant()
    if ($value -notmatch $uuidPattern -or $value -eq [guid]::Empty.ToString()) { throw 'Invalid filesystem UUID.' }
    $value
})
if (@($uuids | Select-Object -Unique).Count -ne $uuids.Count) { throw 'Each disk needs its own filesystem UUID.' }
if (!$MountPoint) { $MountPoint = @(for ($i = 0; $i -lt $disks.Count; $i++) { if ($i) { "/data$($i + 1)" } else { '/data' } }) }
if ($MountPoint.Count -ne $disks.Count) { throw 'Give one mount point per disk.' }
foreach ($point in $MountPoint) {
    if ($point -cnotmatch '^(/[A-Za-z0-9_.-]+)+\z' -or $point -match '/\.\.?(/|$)') { throw "Use a simple absolute mount point: $point" }
}
if (@($MountPoint | Select-Object -Unique).Count -ne $MountPoint.Count) { throw 'Use each mount point once.' }

$config = [ordered]@{
    Distro = $Distro
    Disks = @(for ($i = 0; $i -lt $disks.Count; $i++) {
        [ordered]@{
            UniqueId = $disks[$i].UniqueId.Trim(); Serial = $disks[$i].SerialNumber.Trim(); FsUuid = $uuids[$i]
            MinimumSize = $disks[$i].Size; MaximumSize = $disks[$i].Size; MountPoint = $MountPoint[$i]
        }
    })
}
$specs = @(for ($i = 0; $i -lt $disks.Count; $i++) { "$($uuids[$i]):$($MountPoint[$i])" })
$summary = @(for ($i = 0; $i -lt $disks.Count; $i++) {
    "disk $($disks[$i].Number) ($($disks[$i].FriendlyName)) at $($MountPoint[$i])"
}) -join ', '
if (!$PSCmdlet.ShouldProcess("$Distro, $summary", 'Install a recurring elevated task that takes these entire disks offline in Windows')) {
    if ($WhatIfPreference) {
        Write-Host "Configuration for ${ConfigPath}:"
        Write-Host ($config | ConvertTo-Json -Depth 4)
        Write-Host "Linux changes in ${Distro}:"
        Invoke-Setup (@('--dry-run', 'install') + $specs)
        Write-Host "Scheduled task ${TaskPath}${TaskName} for ${user}: wscript.exe $arguments with highest privileges at sign-in and every ten minutes."
    }
    return
}
Assert-Administrator
if ($PSScriptRoot -notmatch '^[A-Za-z]:\\') { throw 'Use a permanent local Windows directory.' }
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\wscript.exe" -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 10)
$logon = New-ScheduledTaskTrigger -AtLogOn -User $user
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
$done = $false
try {
    $config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
    Invoke-Setup (@('install') + $specs)
    $done = $true
    Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger @($trigger,$logon) `
        -Settings $settings -RunLevel Highest -User $user | Out-Null
} catch {
    if ($done) { Invoke-Setup @('remove', ($uuids -join ',')) }
    Remove-Item -LiteralPath $ConfigPath -ErrorAction SilentlyContinue
    throw
}
Write-Output 'Installed. The first attachment is scheduled in two minutes.'
