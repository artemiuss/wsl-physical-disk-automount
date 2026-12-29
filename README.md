# WSL physical disk automount

[![Checks](https://github.com/artemiuss/wsl-physical-disk-automount/actions/workflows/checks.yml/badge.svg)](https://github.com/artemiuss/wsl-physical-disk-automount/actions/workflows/checks.yml) · [![Release](https://img.shields.io/github/v/release/artemiuss/wsl-physical-disk-automount)](https://github.com/artemiuss/wsl-physical-disk-automount/releases/latest) [![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Keep Docker data, Git worktrees and build output on a dedicated ext4 drive so those writes stay out of your WSL distribution's `ext4.vhdx`. This project reconnects one or more physical drives after a WSL2 restart and restores their bind mounts in both regular and elevated sessions.

## Why move the data?

A coding agent can check out several branches, build containers and run tests for hours. Those jobs can grow `ext4.vhdx` quickly. Deleting the build output frees space inside Linux, but the virtual disk file can still occupy that space on Windows.

To reclaim space you can run [Ubuntu cleanup](https://github.com/artemiuss/sysadmin-toolkit/tree/main/wsl/ubuntu-clean) while WSL is running, then [compact the VHDX](https://github.com/artemiuss/sysadmin-toolkit/tree/main/wsl/compact-vhdx) from Windows. **The compaction step shuts down all WSL distributions.** That interrupts active agents, shells, containers and test runs, even in unrelated projects.

With a separate drive, you can keep using familiar paths such as `/var/lib/docker` and `/srv/projects`. Once you migrate the data and verify the mounts, writes to those paths go to the physical drive. Files elsewhere in the distribution can still grow the VHDX. Moving data won't shrink an existing VHDX automatically.

![An Ubuntu terminal verifies the mounts and shows that Docker uses the physical data partition](docs/images/mounts.png)

The Windows script locates the drive by identity each time, checks its serial number and size, and refuses boot or system disks. The Linux helper verifies the device and filesystem root of each mount. [How namespace repair works](docs/mount-namespaces.md).

> Use a dedicated disk with a current backup. Windows takes the entire disk offline. Stop Docker and other writers before setup. Mounting over an existing directory hides its contents. This project does not migrate data.

## How the pieces fit

```mermaid
flowchart LR
    task[Windows scheduled task] --> ps[PowerShell disk checks]
    ps -->|wsl --mount --bare| drive[Dedicated SSD]
    drive --> data["/data · ext4"]
    ps --> helper[Linux mount helper]
    helper -->|verify and repair| sessions[WSL session namespaces]
    data -->|bind| docker["/var/lib/docker"]
    data -->|bind| repos["/srv/projects"]
```

[Move Docker data and Git worktrees](docs/migration.md) · [Storage and read measurements](docs/measurements.md)

## Guided installation

For a fresh install, extract the release to a permanent Windows directory protected from untrusted writes. Use Windows PowerShell 5.1 as administrator under the WSL distro owner's account. You need Windows 11, WSL2, Ubuntu with systemd, Windows Script Host and VBScript. Prepare a dedicated ext4 disk and record its **filesystem UUID** from `lsblk -f`. The installer never formats a drive.

```powershell
.\Install.ps1 -Distro Ubuntu -WhatIf
.\Install.ps1 -Distro Ubuntu
```

Choose the disk number and enter the UUID when prompted. The preview checks the selection and prints the configuration, the Linux changes and the task without installing anything. After confirmation, setup saves `windows\disk.local.json`, adds a `/data` row if needed, installs the systemd helper and registers an elevated Windows task. Existing matching fstab rows are preserved. Setup refuses existing helper files or task names. Do not run it on top of a manual installation.

For several dedicated disks, give one number, UUID and mount point each. Mount points default to `/data`, `/data2` and so on.

```powershell
.\Install.ps1 -Distro Ubuntu -DiskNumber 2,3 -FsUuid <uuid-1>,<uuid-2> -MountPoint /data,/mnt/fast -WhatIf
```

The first connection is scheduled after two minutes. The task also runs at sign-in and every ten minutes, which may wake an idle WSL VM. To check the current session without changing mounts, run

```powershell
.\windows\Mount-DockerDisk.ps1 -Status
```

Each line starts with `OK`, `WARN` or `FAIL`, and problems come with a suggested fix. The checks cover the configuration, each disk's identity and state, the scheduled task's last result, the outcome of the last run and, through `data-disk-propagate --status`, fstab, systemd units, read-only or failing filesystems, bind sources and every session namespace. The summary reports `Healthy`, `Attached` and `MountsVerified`, and the exit code is 1 when anything failed. The check can start Ubuntu. Follow the [migration guide](docs/migration.md) before adding optional bind mounts.

### Upgrading from v0.2

Scheduled runs of v0.1.0 and v0.2.0 can stop with exit code 1 before checking anything, and then the task cannot reattach the disk. Windows PowerShell 5.1 can leave `$PSScriptRoot` empty in the parameter defaults of an advanced script started with `-File`, which is how the launcher starts it. Copy the new `windows` scripts over the old ones and keep `disk.local.json`. In Ubuntu, install the new helper and both unit files, then reload systemd. The same steps upgrade v0.3.0.

```sh
sudo install -m 0755 linux/data-disk-propagate /usr/local/sbin/
sudo install -m 0644 linux/data-disk-propagate.service linux/data-disk-propagate@.service /etc/systemd/system/
sudo systemctl daemon-reload
```

Then run `-Status` and check that the task's last result is `0`. Bind targets nested inside another bind target from the same disk keep working, as in v0.2.

For an installer-managed setup, stop writers and reverse dependent bind migrations before running `.\Uninstall.ps1`. This removes the managed task, service, helper, configuration and installer-created fstab entry. It leaves data and active mounts in place. Detach separately when safe.

## Manual setup

Use the following steps only if you prefer to manage the installation yourself.

### 1. Identify the disk

Use Windows 11 with WSL2, a systemd-enabled Ubuntu distro and elevated Windows PowerShell 5.1. Run these commands from a local Windows copy of this repository.

```powershell
Get-Disk | Format-List Number,FriendlyName,UniqueId,SerialNumber,Size,IsBoot,IsSystem
Copy-Item .\examples\disk.example.json .\windows\disk.local.json
```

Fill in the exact identifiers, lower-case ext4 partition UUID, size bounds in bytes and distro name. Check the partition UUID with `lsblk -f` when attached. Keep the local JSON private. Use a drive that can be dedicated entirely to WSL.

### 2. Configure Linux

In Ubuntu, verify `findmnt`, `nsenter`, `flock`, `systemd-escape`, `pgrep` and `timeout` are installed. Review [the fstab example](examples/fstab.example) and merge the relevant rows into `/etc/fstab`. Keep existing unrelated entries. Replace the placeholder UUID and create mount targets first. For each bind, prepare its source directory **on the mounted SSD**.

The helper manages the UUID-backed ext4 entry at `/data` and every ext4 row whose options include `x-wsl-physical-disk`. It restores direct child bind sources such as `/data/docker` with simple absolute paths. A bind target may sit inside another bind target from the same disk, such as `/srv/projects/cache` inside `/srv/projects`; parents are mounted first. Nesting across disks is refused. Omit the bind rows if all you need is `/data`. Use the example mount options. Avoid paths with spaces, symlinks and automount triggers.

For more disks, start from [the two-disk fstab](examples/fstab.multi.example) and [the two-disk configuration](examples/disk.multi.example.json). Install `linux/data-disk-propagate@.service` as well and enable one instance per extra mount point, for example `sudo systemctl enable "data-disk-propagate@$(systemd-escape --path /mnt/fast).service"`.

```sh
sudo install -m 0755 linux/data-disk-propagate /usr/local/sbin/
sudo install -m 0644 linux/data-disk-propagate.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable data-disk-propagate.service
```

You can check the example layout before editing the live mount table. This command validates the file and expected UUIDs and mount points without attaching or mounting a disk.

```sh
./linux/data-disk-propagate --validate 00000000-0000-0000-0000-000000000000:/data examples/fstab.example
```

For two disks, verify the UUID and target of each row together. The example places Docker and projects on the first disk and the cache on the second. The UUIDs below are placeholders.

```sh
table=examples/fstab.multi.example
findmnt --tab-file "$table" -o TARGET,FSTYPE,SOURCE
first=00000000-0000-0000-0000-000000000000:/data
second=11111111-1111-1111-1111-111111111111:/mnt/fast
./linux/data-disk-propagate --validate "$first,$second" "$table" && echo OK
```

![Terminal showing two ext4 disks, three bind mounts and a successful offline validation](docs/images/two-disks.png)

### 3. Preview and connect

```powershell
.\windows\Mount-DockerDisk.ps1 -WhatIf
.\windows\Mount-DockerDisk.ps1
```

The preview starts the configured distro and checks its fstab UUID. It skips disk changes and mount repair. After connecting, run these checks in both elevated and regular Ubuntu sessions.

```sh
sudo /usr/local/sbin/data-disk-propagate --check
sudo /usr/local/sbin/data-disk-propagate --status
findmnt -M /data
```

An exit code of zero from `--check` confirms the configured mounts in that session. As root, `--status` only reads and covers every session namespace it can find. Start Docker only after its data directory is mounted. Configure service dependencies separately if Docker starts automatically.

### 4. Optional scheduled reconnect

In Task Scheduler use your distro owner's account, highest privileges and a logon trigger repeated every ten minutes indefinitely. Set the action to `wscript.exe` with arguments `//B //Nologo "C:\Tools\wsl-physical-disk-automount\windows\Mount-DockerDisk.vbs"`. Adjust the path. The launcher requires VBScript and returns the PowerShell exit code. Repeated runs can wake an idle WSL VM.

Keep the elevated task's scripts and configuration in a directory protected from untrusted writes.

## Troubleshooting and removal

Start with `.\windows\Mount-DockerDisk.ps1 -Status` in Windows and `sudo data-disk-propagate --status` in Ubuntu. Every run except `-WhatIf` and `-Status` appends to `windows\Mount-DockerDisk.log` and records its outcome in `windows\Mount-DockerDisk.status.json`. Review `journalctl -u 'data-disk-propagate*'` for the boot services. A conflicting mount stops repair in that session and is left in place. Inspect the source, UUID and bind root before changing it. If attachment fails after taking the disk offline, it stays offline. A disk that is missing does not stop the repair of the others, but the run still fails.

To retire a manual setup, disable the Windows task and stop all writers. Disable the services with `sudo systemctl disable --now data-disk-propagate.service`, adding each `data-disk-propagate@….service` instance you enabled for another disk, and remove the rows you added from fstab. Remove the installed helper, `data-disk-propagate.service` and the `data-disk-propagate@.service` template from `/etc/systemd/system`, then run `sudo systemctl daemon-reload`. After stopping WSL workloads, detach the correct drive with `wsl --unmount \\.\PHYSICALDRIVE<N>`. Verify disk identity before restoring its Windows online state.

## Tests

`bash tests/check.sh` validates mount tables, the systemd units and the installer lifecycle offline. In Windows PowerShell, `.\tests\check.ps1` drives both PowerShell scripts with a stand-in `wsl.exe`. `sudo bash tests/integration.sh` formats loop-backed ext4 images and runs restart, partial attach, lost mount, conflict and diagnosis scenarios in private namespaces. It leaves the host's mounts, fstab and systemd alone. [Compare build and Docker workloads](docs/measurements.md#measure-your-own-workloads) on your drives with `tools/benchmark.sh`.

[MIT license](LICENSE)

[Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md)
