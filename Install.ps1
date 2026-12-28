#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess, ConfirmImpact='High')]
param(
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9._-]*$')][string]$Distro = 'Ubuntu',
    [ValidateRange(0,2147483647)][int]$DiskNumber,
    [string]$FsUuid,
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
$folder = Join-Path $PSScriptRoot 'windows'
$configPath = Join-Path $folder 'disk.local.json'
$taskName = 'WSL physical disk automount'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$arguments = '//B //Nologo "{0}"' -f (Join-Path $folder 'Mount-DockerDisk.vbs')
$task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
function Invoke-Setup([string]$Operation) {
    & "$env:SystemRoot\System32\wsl.exe" -d $Distro -u root --cd $PSScriptRoot --exec /bin/sh linux/setup.sh $Operation $FsUuid
    if ($LASTEXITCODE) { throw "Linux setup failed ($Operation)." }
}
function Assert-Administrator {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run as administrator using the distro owner account.'
    }
}
if ($Remove) {
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $Distro = $config.Distro
    $FsUuid = $config.FsUuid
    if (!$task -or @($task.Actions).Count -ne 1 -or $task.Actions.Arguments -ne $arguments -or $task.State -eq 'Running') {
        throw 'Check the existing task and wait for any running check to finish.'
    }
    if ($Distro -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$' -or $FsUuid -notmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$') {
        throw 'Check the distro name and UUID in disk.local.json.'
    }
    if ($PSCmdlet.ShouldProcess($Distro, 'Remove the managed task, service and local configuration')) {
        Assert-Administrator
        $wasEnabled = $task.State -ne 'Disabled'
        Disable-ScheduledTask -InputObject $task | Out-Null
        try { Invoke-Setup remove }
        catch { if ($wasEnabled) { Enable-ScheduledTask -InputObject $task | Out-Null }; throw }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
        Remove-Item -LiteralPath $configPath
    }
    return
}
if ($task -or (Test-Path -LiteralPath $configPath)) { throw 'Existing installation or configuration found.' }
$available = @(Get-Disk | Where-Object { !$_.IsSystem -and !$_.IsBoot -and $_.UniqueId -and $_.SerialNumber })
if (!$available.Count) { throw 'No eligible data disks found.' }
if (!$PSBoundParameters.ContainsKey('DiskNumber')) {
    $available | Format-Table Number,FriendlyName,SerialNumber,Size,IsOffline | Out-Host
    $choice = Read-Host 'Number of the dedicated ext4 disk'
    if ($choice -notmatch '^\d+$') { throw 'A disk number is required.' }
    $DiskNumber = [int]$choice
}
$candidates = @($available | Where-Object Number -eq $DiskNumber)
if ($candidates.Count -ne 1) { throw 'Select one eligible disk.' }
$disk = $candidates[0]
if (!$FsUuid) { $FsUuid = Read-Host 'Filesystem UUID from lsblk -f' }
$FsUuid = $FsUuid.Trim().ToLowerInvariant()
if ($FsUuid -notmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or $FsUuid -eq [guid]::Empty.ToString()) {
    throw 'Invalid filesystem UUID.'
}
$config = [ordered]@{
    Distro=$Distro; FsUuid=$FsUuid; UniqueId=$disk.UniqueId.Trim(); Serial=$disk.SerialNumber.Trim()
    MinimumSize=$disk.Size; MaximumSize=$disk.Size
}
if (!$PSCmdlet.ShouldProcess("$Distro, disk $DiskNumber ($($disk.FriendlyName))", 'Install a recurring elevated task that takes this entire disk offline in Windows')) { return }
Assert-Administrator
if ($PSScriptRoot -notmatch '^[A-Za-z]:\\') { throw 'Use a permanent local Windows directory.' }
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\wscript.exe" -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 10)
$logon = New-ScheduledTaskTrigger -AtLogOn -User $user
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
$done = $false
try {
    $config | ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
    Invoke-Setup install
    $done = $true
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($trigger,$logon) -Settings $settings -RunLevel Highest -User $user | Out-Null
} catch {
    if ($done) { Invoke-Setup remove }
    Remove-Item -LiteralPath $configPath -ErrorAction SilentlyContinue
    throw
}
Write-Output 'Installed. The first attachment is scheduled in two minutes.'
