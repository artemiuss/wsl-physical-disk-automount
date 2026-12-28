# WSL physical disk automount

[![Checks](https://github.com/artemiuss/wsl-physical-disk-automount/actions/workflows/checks.yml/badge.svg)](https://github.com/artemiuss/wsl-physical-disk-automount/actions/workflows/checks.yml) · [![Release](https://img.shields.io/github/v/release/artemiuss/wsl-physical-disk-automount)](https://github.com/artemiuss/wsl-physical-disk-automount/releases/latest) [![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Keep Docker data, Git worktrees and build output on a dedicated ext4 drive so those writes stay out of your WSL distribution's `ext4.vhdx`. This project reconnects the physical drive after a WSL2 restart and restores its bind mounts in both regular and elevated sessions.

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

Choose the disk number and enter the UUID when prompted. The preview checks selection without installing anything. After confirmation, setup saves `windows\disk.local.json`, adds a `/data` row if needed, installs the systemd helper and registers an elevated Windows task. Existing matching fstab rows are preserved. Setup refuses existing helper files or task names. Do not run it on top of a manual installation.

The first connection is scheduled after two minutes. The task also runs at sign-in and every ten minutes, which may wake an idle WSL VM. To check the current session without changing mounts, run

```powershell
.\windows\Mount-DockerDisk.ps1 -Status
```

Look for both `Attached` and `MountsVerified`. The check can start Ubuntu. Follow the [migration guide](docs/migration.md) before adding optional bind mounts.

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

The helper expects a single UUID-backed ext4 entry at `/data`. It manages direct child bind sources such as `/data/docker` with simple absolute paths. Omit the bind rows if all you need is `/data`. Use the example mount options. Avoid paths with spaces, symlinks and automount triggers.

```sh
sudo install -m 0755 linux/data-disk-propagate /usr/local/sbin/
sudo install -m 0644 linux/data-disk-propagate.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable data-disk-propagate.service
```

You can check the example layout before editing the live mount table. This command validates the file and expected UUID without attaching or mounting a disk.

```sh
./linux/data-disk-propagate --validate 00000000-0000-0000-0000-000000000000 examples/fstab.example
```

### 3. Preview and connect

```powershell
.\windows\Mount-DockerDisk.ps1 -WhatIf
.\windows\Mount-DockerDisk.ps1
```

The preview starts the configured distro and checks its fstab UUID. It skips disk changes and mount repair. After connecting, run these checks in both elevated and regular Ubuntu sessions.

```sh
sudo /usr/local/sbin/data-disk-propagate --check
findmnt -M /data
```

An exit code of zero from `--check` confirms the configured mounts in that session. Start Docker only after its data directory is mounted. Configure service dependencies separately if Docker starts automatically.

### 4. Optional scheduled reconnect

In Task Scheduler use your distro owner's account, highest privileges and a logon trigger repeated every ten minutes indefinitely. Set the action to `wscript.exe` with arguments `//B //Nologo "C:\Tools\wsl-physical-disk-automount\windows\Mount-DockerDisk.vbs"`. Adjust the path. The launcher requires VBScript and returns the PowerShell exit code. Repeated runs can wake an idle WSL VM.

Keep the elevated task's scripts and configuration in a directory protected from untrusted writes.

## Troubleshooting and removal

Review `journalctl -u data-disk-propagate.service`. A conflicting mount stops repair. Inspect the source, UUID and bind root before changing it. If attachment fails after taking the disk offline, it stays offline.

To retire a manual setup, disable the Windows task, stop all writers, disable the service with `sudo systemctl disable --now data-disk-propagate.service` and remove the rows you added from fstab. Remove the installed helper and service, then run `sudo systemctl daemon-reload`. After stopping WSL workloads, detach the correct drive with `wsl --unmount \\.\PHYSICALDRIVE<N>`. Verify disk identity before restoring its Windows online state.

[MIT license](LICENSE)

[Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md)
