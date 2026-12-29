# Offline Windows PowerShell tests. wsl.exe, disks and scheduled tasks are
# replaced by stand-ins, so nothing is attached, mounted or registered.
param([string]$TempRoot = [IO.Path]::GetTempPath())
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$work = Join-Path $TempRoot ('wsl-automount-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$state = Join-Path $work 'state'
New-Item -ItemType Directory -Path $state | Out-Null
$mount = Join-Path $root 'windows\Mount-DockerDisk.ps1'
$installer = Join-Path $root 'Install.ps1'
$u1 = 'aaaaaaaa-1111-4111-8111-111111111111'
$u2 = 'bbbbbbbb-2222-4222-8222-222222222222'
# The scripts must leave WSL_UTF8 as they found it. Start without it.
$savedUtf8 = $env:WSL_UTF8
$env:WSL_UTF8 = $null

function Assert-True($Condition, [string]$Message) { if (-not $Condition) { throw "Assertion failed: $Message" } }
function Assert-Throws([scriptblock]$Block, [string]$Pattern) {
    try { & $Block } catch {
        if ($_.Exception.Message -like $Pattern) { return }
        throw "Expected '$Pattern' but got '$($_.Exception.Message)'"
    }
    throw "Expected an error like '$Pattern'"
}

# A console program, so Windows PowerShell treats it as a native command with
# real exit codes and stderr. Files in $env:FAKE_WSL_STATE script its answers.
$fake = Join-Path $work 'fake-wsl.exe'
Add-Type -OutputType ConsoleApplication -OutputAssembly $fake -TypeDefinition @'
using System;
using System.IO;
public static class FakeWsl {
    static string state = Environment.GetEnvironmentVariable("FAKE_WSL_STATE");
    static string F(string name) { return Path.Combine(state, name); }
    static int Code(string name) { return File.Exists(F(name)) ? int.Parse(File.ReadAllText(F(name)).Trim()) : 0; }
    public static int Main(string[] args) {
        File.AppendAllText(F("calls.log"), string.Join("|", args) + Environment.NewLine);
        if (Environment.GetEnvironmentVariable("WSL_UTF8") != "1") File.WriteAllText(F("no-utf8"), "");
        if (File.Exists(F("stderr"))) Console.Error.WriteLine(File.ReadAllText(F("stderr")).Trim());
        int i = Array.IndexOf(args, "--mount");
        if (i >= 0) {
            string number = args[i + 1].Substring(args[i + 1].IndexOf("DRIVE") + 5);
            if (File.Exists(F("mount-fails"))) { Console.WriteLine("Failed to attach disk"); return -1; }
            if (File.Exists(F("drive-" + number))) {
                string uuid = File.ReadAllText(F("drive-" + number)).Trim();
                // attach-delay: how many probes miss the partition, as before udev links it.
                if (File.Exists(F("attach-delay"))) File.Copy(F("attach-delay"), F("pending-" + uuid));
                else File.WriteAllText(F("attached-" + uuid), "");
            }
            if (File.Exists(F("mount-reports-failure"))) { Console.WriteLine("Reported failure"); return -1; }
            return 0;
        }
        int t = Array.IndexOf(args, "test");
        if (t >= 0) {
            string path = args[t + 2];
            string id = path.Substring(path.LastIndexOf('/') + 1);
            if (File.Exists(F("pending-" + id))) {
                int left = Code("pending-" + id);
                if (left > 0) { File.WriteAllText(F("pending-" + id), (left - 1).ToString()); return 1; }
                File.Delete(F("pending-" + id));
                File.WriteAllText(F("attached-" + id), "");
            }
            return File.Exists(F("attached-" + id)) ? 0 : 1;
        }
        if (Array.IndexOf(args, "--validate") >= 0) return Code("validate-exit");
        if (Array.IndexOf(args, "--status") >= 0) {
            if (File.Exists(F("status-output"))) Console.Write(File.ReadAllText(F("status-output")));
            return Code("status-exit");
        }
        if (Array.IndexOf(args, "--check") >= 0) return Code("check-exit");
        if (Array.IndexOf(args, "-ec") >= 0) { Console.WriteLine("done: 0 namespace(s) fixed"); return Code("repair-exit"); }
        if (Array.IndexOf(args, "linux/setup.sh") >= 0) { Console.WriteLine("setup ran"); return Code("setup-exit"); }
        return 0;
    }
}
'@
$env:FAKE_WSL_STATE = $state

function Reset-State {
    Get-ChildItem -LiteralPath $state | Remove-Item -Force
    Get-ChildItem -LiteralPath $work -Filter 'run.*' | Remove-Item -Force
    $global:SetDiskCalls = @()
    $global:TaskCalls = @()
}
function Set-Fake([string]$Name, [string]$Value = '') { [IO.File]::WriteAllText((Join-Path $state $Name), $Value) }
function Get-Calls { $log = Join-Path $state 'calls.log'; if (Test-Path $log) { @(Get-Content $log) } else { @() } }
function Write-Config([string]$Path, $Object) { $Object | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Path -Encoding UTF8 }
$log = Join-Path $work 'run.log'
$statusFile = Join-Path $work 'run.status.json'
function Invoke-Mount { param([hashtable]$Extra = @{})
    & $mount -ConfigPath $script:config -LogPath $log -WslExe $fake @Extra
}

# Stand-ins for the storage and scheduled task commands. Both modules define
# them as functions, so load the modules first: a later automatic import would
# replace the stand-ins with the real commands.
Import-Module Storage, ScheduledTasks
function global:Get-Disk { $global:MockDisks }
function global:Set-Disk { param($InputObject, $Number, $IsOffline)
    $disk = if ($InputObject) { $InputObject } else { @($global:MockDisks | Where-Object Number -eq $Number)[0] }
    $disk.IsOffline = $IsOffline
    $global:SetDiskCalls += $disk.Number
}
function global:Get-ScheduledTask { param($TaskName, $TaskPath, $ErrorAction)
    @($global:MockTasks | Where-Object { (!$TaskName -or $_.TaskName -eq $TaskName) -and (!$TaskPath -or $_.TaskPath -eq $TaskPath) })
}
function global:Get-ScheduledTaskInfo { param([Parameter(ValueFromPipeline)]$InputObject) process { $InputObject.Info } }
function global:Register-ScheduledTask { param($TaskName, $TaskPath, $Action, $Trigger, $Settings, $RunLevel, $User)
    $global:TaskCalls += "register $TaskPath$TaskName $RunLevel"
}
function global:Unregister-ScheduledTask { param($InputObject, $Confirm) $global:TaskCalls += "unregister $($InputObject.TaskName)" }
function global:Disable-ScheduledTask { param($InputObject) $global:TaskCalls += "disable $($InputObject.TaskName)" }
function global:Enable-ScheduledTask { param($InputObject) $global:TaskCalls += "enable $($InputObject.TaskName)" }
# Never let a test reach a real disk or task.
function Assert-StandIns {
    foreach ($name in 'Get-Disk', 'Set-Disk', 'Get-ScheduledTask', 'Get-ScheduledTaskInfo', 'Register-ScheduledTask',
        'Unregister-ScheduledTask', 'Disable-ScheduledTask', 'Enable-ScheduledTask') {
        $command = Get-Command $name -CommandType Function
        if ($command.Module -or $command.Definition -notmatch 'Mock|Calls|Info') { throw "Stand-in for $name is not active." }
    }
}
Assert-StandIns
function New-MockDisk($Number, $UniqueId, $Serial, [bool]$Offline = $false) {
    [pscustomobject]@{ Number = $Number; UniqueId = $UniqueId; SerialNumber = $Serial; FriendlyName = "Mock SSD $Number"
        Size = 1000; IsOffline = $Offline; IsBoot = $false; IsSystem = $false }
}
function New-MockTask([string]$Arguments, [int]$Result, [string]$State = 'Ready', [string]$RunLevel = 'Highest') {
    [pscustomobject]@{ TaskName = 'Mock task'; TaskPath = '\Mock\'; State = $State
        Actions = @([pscustomobject]@{ Arguments = $Arguments }); Principal = [pscustomobject]@{ RunLevel = $RunLevel }
        Info = [pscustomobject]@{ LastTaskResult = $Result; LastRunTime = [datetime]'2026-01-01' } }
}

try {
    foreach ($example in 'disk.example.json', 'disk.multi.example.json') {
        Assert-Throws { & $mount -ConfigPath "$root\examples\$example" -WslExe $fake -WhatIf } 'Invalid or incomplete disk*'
    }
    'Placeholder rejection passed'

    $flat = [ordered]@{ UniqueId = 'Fixture-A'; Serial = 'SER-A'; FsUuid = $u1; MinimumSize = 1000; MaximumSize = 1000; Distro = 'Ubuntu' }
    $script:config = Join-Path $work 'flat.json'
    Write-Config $config $flat
    $global:MockDisks = @(New-MockDisk 3 'Fixture-A' 'SER-A' $true)

    # Already attached. WSL warnings on stderr must not abort the run.
    foreach ($noisy in $false, $true) {
        Reset-State
        Set-Fake "attached-$u1"
        if ($noisy) { Set-Fake 'stderr' 'wsl: a warning printed on stderr' }
        Invoke-Mount | Out-Null
        $calls = @(Get-Calls)
        Assert-True ($calls -contains "-d|Ubuntu|-u|root|--exec|/usr/local/sbin/data-disk-propagate|--validate|$u1") 'validate call'
        Assert-True (@($calls -like '*--mount*').Count -eq 0) 'no attach when attached'
        Assert-True (@($calls -like '*|-ec|*').Count -eq 1) 'one repair call'
        Assert-True ((Get-Content $statusFile -Raw | ConvertFrom-Json).Succeeded) 'status file records success'
        Assert-True ((Get-Content $log -Raw) -like '*already attached*') 'log written'
    }
    'Attached disk and stderr warning checks passed'

    $multi = [ordered]@{ Distro = 'Ubuntu'; Disks = @(
        [ordered]@{ UniqueId = 'Fixture-A'; Serial = 'SER-A'; FsUuid = $u1; MinimumSize = 1000; MaximumSize = 1000; MountPoint = '/data' },
        [ordered]@{ UniqueId = 'Fixture-B'; Serial = 'SER-B'; FsUuid = $u2; MinimumSize = 900; MaximumSize = 1100; MountPoint = '/mnt/fast' }) }
    $script:config = Join-Path $work 'multi.json'
    Write-Config $config $multi

    # The second disk is attached and both are validated together.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'SER-B'))
    Set-Fake "attached-$u1"
    Set-Fake 'drive-7' $u2
    Invoke-Mount | Out-Null
    $calls = @(Get-Calls)
    Assert-True ($calls -contains "-d|Ubuntu|-u|root|--exec|/usr/local/sbin/data-disk-propagate|--validate|${u1}:/data,${u2}:/mnt/fast") 'validate both'
    Assert-True ($calls -contains '--mount|\\.\PHYSICALDRIVE7|--bare') 'attach disk 7'
    Assert-True ($global:SetDiskCalls -contains 7) 'disk 7 taken offline'

    # A preview changes nothing and writes no log.
    Reset-State
    Set-Fake "attached-$u1"
    Set-Fake 'drive-7' $u2
    Invoke-Mount @{ WhatIf = $true } | Out-Null
    $calls = @(Get-Calls)
    Assert-True (@($calls -like '*--mount*').Count -eq 0 -and @($calls -like '*|-ec|*').Count -eq 0) 'preview does not attach or repair'
    Assert-True ($global:SetDiskCalls.Count -eq 0) 'preview keeps disks online'
    Assert-True (-not (Test-Path $log) -and -not (Test-Path $statusFile)) 'preview writes no files'

    # wsl --mount reports a failure for an attach that happened.
    Reset-State
    Set-Fake "attached-$u1"
    Set-Fake 'drive-7' $u2
    Set-Fake 'mount-reports-failure'
    Invoke-Mount | Out-Null

    # A missing drive fails the run, but the other one is still repaired.
    Reset-State
    $global:MockDisks = @(New-MockDisk 3 'Fixture-A' 'SER-A' $true)
    Set-Fake "attached-$u1"
    Assert-Throws { Invoke-Mount } "*Disk ${u2}: Expected exactly one disk*"
    Assert-True (@(@(Get-Calls) | Where-Object { $_ -like '*|-ec|*' }).Count -eq 1) 'repair still runs'
    Assert-True (-not (Get-Content $statusFile -Raw | ConvertFrom-Json).Succeeded) 'status file records failure'

    # A failed attach is reported with the WSL message.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'SER-B'))
    Set-Fake 'mount-fails'
    Assert-Throws { Invoke-Mount } '*wsl --mount failed with exit code -1: Failed to attach disk*'

    # Disagreement with fstab stops everything before a disk goes offline.
    Reset-State
    Set-Fake 'validate-exit' '1'
    Assert-Throws { Invoke-Mount } 'WSL configuration check failed*'
    $calls = @(Get-Calls)
    Assert-True (@($calls -like '*--mount*').Count -eq 0 -and $global:SetDiskCalls.Count -eq 0) 'nothing attached'

    # Wrong serial number or size refuses the attach.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'OTHER'))
    Set-Fake "attached-$u1"
    Assert-Throws { Invoke-Mount } '*serial number mismatch*'

    # A disk that fails its identity checks while its UUID is visible: the
    # repair would mount whatever device holds that UUID, so it is skipped.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'OTHER' $true))
    Set-Fake "attached-$u1"
    Set-Fake "attached-$u2"
    Assert-Throws { Invoke-Mount } '*serial number mismatch*'
    Assert-True (@(@(Get-Calls) -like '*|-ec|*').Count -eq 0) 'no repair while an unverified UUID is visible'

    # The UUID is visible but the configured disk is online in Windows, so
    # another device holds that UUID.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'SER-B'))
    Set-Fake "attached-$u1"
    Set-Fake "attached-$u2"
    Assert-Throws { Invoke-Mount } '*visible in WSL but this Windows disk is online*'
    $calls = @(Get-Calls)
    Assert-True (@($calls -like '*|-ec|*').Count -eq 0 -and @($calls -like '*--mount*').Count -eq 0) 'duplicate UUID: no attach or repair'
    Assert-True ($global:SetDiskCalls.Count -eq 0) 'duplicate UUID: disk stays online'

    # wsl --mount returns before udev links the partition by UUID.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'SER-B'))
    Set-Fake "attached-$u1"
    Set-Fake 'drive-7' $u2
    Set-Fake 'attach-delay' '1'
    Invoke-Mount | Out-Null
    Assert-True (@(@(Get-Calls) -like '*|-ec|*').Count -eq 1) 'repair after a late udev link'
    Assert-True ((Get-Content $statusFile -Raw | ConvertFrom-Json).Succeeded) 'late udev link succeeds'

    # The link is still missing after all ten probes and appears right after.
    # The disk passed its identity checks, so the other disk is still repaired.
    Reset-State
    Set-Fake "attached-$u1"
    Set-Fake 'drive-7' $u2
    Set-Fake 'attach-delay' '10'
    Assert-Throws { Invoke-Mount } "*Disk ${u2}: wsl --mount succeeded but*still absent*"
    Assert-True (@(@(Get-Calls) -like '*|-ec|*').Count -eq 1) 'repair after a verified disk failed to appear'

    # Patterns anchor at the very end. A trailing newline is not accepted.
    foreach ($bad in @(@{ FsUuid = "$u1`n" }, @{ Distro = "Ubuntu`n" })) {
        $entry = [ordered]@{ UniqueId = 'Fixture-A'; Serial = 'SER-A'; FsUuid = $u1; MinimumSize = 1000; MaximumSize = 1000; Distro = 'Ubuntu' }
        foreach ($key in $bad.Keys) { $entry[$key] = $bad[$key] }
        # One file per case: on \\wsl.localhost, overwriting a file that was just read can fail with a sharing violation.
        $script:config = Join-Path $work "newline-$($bad.Keys).json"
        Write-Config $config $entry
        Assert-Throws { Invoke-Mount @{ WhatIf = $true } } 'Invalid or incomplete disk*'
    }
    $script:config = Join-Path $work 'multi.json'

    # wsl.exe gets WSL_UTF8=1, and the caller's environment is left as it was.
    Assert-True (-not (Test-Path (Join-Path $state 'no-utf8'))) 'WSL_UTF8 set for wsl.exe'
    Assert-True ($null -eq $env:WSL_UTF8) 'WSL_UTF8 restored after Mount-DockerDisk.ps1'
    'Multiple disk, preview and failure checks passed'

    # Declining at the -Confirm prompt is not recorded as a success. A child
    # process answers the prompts from stdin, so it needs its own stand-ins.
    Reset-State
    $flatConfig = Join-Path $work 'flat.json'
    $wrapper = Join-Path $work 'confirm.ps1'
    Set-Content -LiteralPath $wrapper -Encoding UTF8 -Value @'
param($Mount, $Config, $Log, $Fake, $State)
$ErrorActionPreference = 'Stop'
$env:FAKE_WSL_STATE = $State
Import-Module Storage
$global:Disks = @([pscustomobject]@{ Number = 3; UniqueId = 'Fixture-A'; SerialNumber = 'SER-A'; FriendlyName = 'Mock SSD 3'
    Size = 1000; IsOffline = $false; IsBoot = $false; IsSystem = $false })
function global:Get-Disk { $global:Disks }
function global:Set-Disk { param($InputObject, $Number, $IsOffline) throw 'Set-Disk must not run after a declined prompt.' }
& $Mount -ConfigPath $Config -LogPath $Log -WslExe $Fake -Confirm
'@
    $psi = New-Object Diagnostics.ProcessStartInfo "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mount "{1}" -Config "{2}" -Log "{3}" -Fake "{4}" -State "{5}"' -f
        $wrapper, $mount, $flatConfig, $log, $fake, $state)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $child = [Diagnostics.Process]::Start($psi)
    $stdout = $child.StandardOutput.ReadToEndAsync()
    $stderr = $child.StandardError.ReadToEndAsync()
    # Two prompts are expected: attach and repair. Spare answers are ignored.
    1..5 | ForEach-Object { $child.StandardInput.WriteLine('n') }
    $child.StandardInput.Close()
    if (-not $child.WaitForExit(120000)) { $child.Kill(); throw 'The -Confirm run did not finish.' }
    $saved = Get-Content $statusFile -Raw | ConvertFrom-Json
    Assert-True ($child.ExitCode -eq 0) "declined run exit code $($child.ExitCode): $($stdout.Result) $($stderr.Result)"
    Assert-True (-not $saved.Succeeded -and $saved.Message -like '*Declined*attaching disk 3*repairing the mounts*') "declined run recorded: $($saved.Message)"
    $calls = @(Get-Calls)
    Assert-True (@($calls -like '*--mount*').Count -eq 0 -and @($calls -like '*|-ec|*').Count -eq 0) 'declined run changed nothing'
    'Confirmation checks passed'

    # -Status reads only. Healthy, then a failing task and a missing mount.
    Reset-State
    $global:MockDisks = @((New-MockDisk 3 'Fixture-A' 'SER-A' $true), (New-MockDisk 7 'Fixture-B' 'SER-B' $true))
    Set-Fake "attached-$u1"
    Set-Fake "attached-$u2"
    $launcher = Join-Path $root 'windows\Mount-DockerDisk.vbs'
    $global:MockTasks = @(New-MockTask "//B //Nologo `"$launcher`"" 0)
    Set-Fake 'status-output' "OK`tfstab`t2 managed disk(s)`t`nOK`tnamespace mnt:[1]`tsystemd (PID 1): all mounts present`t`n"
    $report = Invoke-Mount @{ Status = $true } 6>$null
    # VBScript is an optional Windows feature, and some CI images lack it.
    $vbscript = Test-Path "$env:SystemRoot\System32\vbscript.dll"
    Assert-True ($report.Healthy -eq $vbscript -and $report.Attached -and $report.MountsVerified) 'healthy report'
    Assert-True (@(@(Get-Calls) | Where-Object { $_ -like '*--mount*' -or $_ -like '*|-ec|*' }).Count -eq 0) 'status changes nothing'

    Reset-State
    Set-Fake "attached-$u1"
    $global:MockTasks = @(New-MockTask "//B //Nologo `"$launcher`"" 1)
    Set-Fake 'status-output' "FAIL`tnamespace mnt:[2]`tWSL init handle 12: /var/lib/docker: missing or incorrect mount`tsudo /usr/local/sbin/data-disk-propagate`n"
    Set-Fake 'status-exit' '1'
    $report = Invoke-Mount @{ Status = $true } 6>$null
    Assert-True (-not $report.Healthy -and -not $report.Attached -and -not $report.MountsVerified) 'unhealthy report'
    Assert-True (@($report.Checks | Where-Object { $_.Level -eq 'FAIL' -and $_.Check -eq 'Task' }).Count -eq 1) 'task result reported'
    Assert-True (@($report.Checks | Where-Object { $_.Level -eq 'FAIL' -and $_.Detail -like '*offline in Windows*' }).Count -eq 1) 'missing partition explained'
    Assert-True (@($report.Checks | Where-Object { $_.Check -like 'Linux: namespace*' -and $_.Fix }).Count -eq 1) 'Linux check with fix'

    # A failure on the Windows side alone sets exit code 1. Every wsl.exe call
    # returns 0 here, so only the script's own exit code can produce it.
    Reset-State
    Set-Fake "attached-$u1"
    Set-Fake "attached-$u2"
    $global:MockTasks = @(New-MockTask "//B //Nologo `"$launcher`"" 1)
    Set-Fake 'status-output' "OK`tfstab`t2 managed disk(s)`t`nOK`tnamespace mnt:[1]`tsystemd (PID 1): all mounts present`t`n"
    $global:LASTEXITCODE = 0
    $report = Invoke-Mount @{ Status = $true } 6>$null
    Assert-True ($LASTEXITCODE -eq 1) 'Windows-only failure sets exit code 1'
    Assert-True (-not $report.Healthy -and $report.Attached -and $report.MountsVerified) 'only the task failed'

    # A helper from v0.2 has no --status. It can only vouch for one disk.
    Reset-State
    Set-Fake "attached-$u1"
    Set-Fake "attached-$u2"
    $global:MockTasks = @()
    Set-Fake 'status-output' 'usage: data-disk-propagate [--check|--validate UUID [fstab]|--fix]'
    Set-Fake 'status-exit' '1'
    $report = Invoke-Mount @{ Status = $true } 6>$null
    Assert-True (-not $report.MountsVerified -and -not $report.Healthy) 'v0.2 helper cannot verify two disks'
    $script:config = Join-Path $work 'flat.json'
    $global:MockDisks = @(New-MockDisk 3 'Fixture-A' 'SER-A' $true)
    $report = Invoke-Mount @{ Status = $true } 6>$null
    Assert-True ($report.MountsVerified -and $report.Healthy -eq $vbscript) 'v0.2 helper fallback'
    Assert-True (@($report.Checks | Where-Object { $_.Level -eq 'WARN' -and $_.Check -eq 'Task' }).Count -eq 1) 'missing task warned'
    'Status checks passed'

    # Guided installation preview, single and multiple disks.
    $global:MockTasks = @()
    $global:MockDisks = @((New-MockDisk 42 'Fixture-A' 'SER-A'), (New-MockDisk 43 'Fixture-B' 'SER-B'))
    $installConfig = Join-Path $work 'installed.json'
    $common = @{ ConfigPath = $installConfig; WslExe = $fake; TaskName = 'Test task'; TaskPath = '\wsl-automount-test\' }
    Reset-State
    & $installer -DiskNumber 42 -FsUuid $u1 -WhatIf @common 6>$null
    Assert-True (@(Get-Calls) -like "*|linux/setup.sh|--dry-run|install|${u1}:/data").Count 'single dry run'
    Assert-True (-not (Test-Path $installConfig)) 'preview writes no configuration'
    Reset-State
    & $installer -DiskNumber 42,43 -FsUuid $u1,$u2.ToUpper() -MountPoint /data,/mnt/fast -WhatIf @common 6>$null
    Assert-True (@(Get-Calls) -like "*|--dry-run|install|${u1}:/data|${u2}:/mnt/fast").Count 'multi dry run'
    Assert-Throws { & $installer -DiskNumber 44 -FsUuid $u1 -WhatIf @common } 'Select one eligible*'
    Assert-Throws { & $installer -DiskNumber 42 -FsUuid 'invalid' -WhatIf @common } 'Invalid filesystem UUID*'
    Assert-Throws { & $installer -DiskNumber 42,42 -FsUuid $u1,$u2 -WhatIf @common } 'Select each disk once*'
    Assert-Throws { & $installer -DiskNumber 42,43 -FsUuid $u1,$u1 -WhatIf @common } 'Each disk needs its own*'
    Assert-Throws { & $installer -DiskNumber 42,43 -FsUuid $u1,$u2 -MountPoint /data -WhatIf @common } 'Give one mount point*'
    Assert-Throws { & $installer -DiskNumber 42 -FsUuid $u1 -MountPoint data -WhatIf @common } 'Use a simple absolute*'
    Assert-Throws { & $installer -DiskNumber 42 -FsUuid $u1 -MountPoint "/data`n" -WhatIf @common } 'Use a simple absolute*'
    Assert-Throws { & $installer -Distro "Ubuntu`n" -DiskNumber 42 -FsUuid $u1 -WhatIf @common } '*Distro*'
    $badPath = @{} + $common
    $badPath.TaskPath = "\wsl-automount-test\`n"
    Assert-Throws { & $installer -DiskNumber 42 -FsUuid $u1 -WhatIf @badPath } '*TaskPath*'
    # Removal reads the distro back from the configuration. The parameter's
    # pattern already rejects it on assignment.
    Write-Config $installConfig ([ordered]@{ Distro = "Ubuntu`n"; Disks = @([ordered]@{ FsUuid = $u1 }) })
    $global:MockTasks = @([pscustomobject]@{ TaskName = 'Test task'; TaskPath = '\wsl-automount-test\'; State = 'Ready'
        Actions = @([pscustomobject]@{ Arguments = ('//B //Nologo "{0}"' -f (Join-Path $root 'windows\Mount-DockerDisk.vbs')) }) })
    Assert-Throws { & $installer -Remove -WhatIf @common } '*Distro*'
    $global:MockTasks = @()
    Remove-Item -LiteralPath $installConfig
    Assert-True (-not (Test-Path (Join-Path $state 'no-utf8'))) 'installer sets WSL_UTF8 for wsl.exe'
    Assert-True ($null -eq $env:WSL_UTF8) 'WSL_UTF8 restored after Install.ps1'
    Set-Fake 'setup-exit' '1'
    Assert-Throws { & $installer -DiskNumber 42 -FsUuid $u1 -WhatIf @common 6>$null } 'Linux setup failed*'
    'Installer preview checks passed'

    # The scheduled task starts the script with -File and no arguments. Windows
    # PowerShell 5.1 leaves $PSScriptRoot empty in the parameter defaults of an
    # advanced script started that way. Both runs stop at the missing file.
    foreach ($run in @(@("$root\windows\Mount-DockerDisk.ps1", '-WhatIf'), @($installer, '-Remove', '-WhatIf'))) {
        $output = & {
            $ErrorActionPreference = 'Continue'
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File @run 2>&1 | Out-String
        }
        $flat = $output -replace '\s', ''
        if ($flat -match 'Cannotbindargument' -or $flat -notmatch 'windows\\disk\.local\.json') {
            throw "Default configuration path failed for $($run[0]): $output"
        }
    }
    'Default configuration path checks passed'

    Assert-StandIns

    # The real install path needs an elevated session and a local folder.
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($admin -and $root -match '^[A-Za-z]:\\') {
        Reset-State
        & $installer -DiskNumber 42,43 -FsUuid $u1,$u2 -MountPoint /data,/mnt/fast -Confirm:$false @common 6>$null | Out-Null
        Assert-True ($global:TaskCalls -contains 'register \wsl-automount-test\Test task Highest') 'task registered'
        Assert-True (@(Get-Calls) -like "*|linux/setup.sh|install|${u1}:/data|${u2}:/mnt/fast").Count 'Linux install'
        $saved = Get-Content $installConfig -Raw | ConvertFrom-Json
        Assert-True ($saved.Disks.Count -eq 2 -and $saved.Disks[1].MountPoint -eq '/mnt/fast') 'configuration saved'
        $arguments = '//B //Nologo "{0}"' -f $launcher
        $global:MockTasks = @([pscustomobject]@{ TaskName = 'Test task'; TaskPath = '\wsl-automount-test\'; State = 'Ready'
            Actions = @([pscustomobject]@{ Arguments = $arguments }) })
        & (Join-Path $root 'Uninstall.ps1') -Confirm:$false @common 6>$null
        Assert-True (@(Get-Calls) -like "*|linux/setup.sh|remove|$u1,$u2").Count 'Linux removal'
        Assert-True ($global:TaskCalls -contains 'unregister Test task') 'task removed'
        Assert-True (-not (Test-Path $installConfig)) 'configuration removed'
        'Installer lifecycle checks passed'
    } else {
        'Installer lifecycle checks skipped: they need an elevated session and a local folder'
    }
} finally {
    $env:WSL_UTF8 = $savedUtf8
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
