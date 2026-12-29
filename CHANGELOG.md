# Changelog

## v0.3.0

- Fix scheduled runs, which could stop with exit code 1 before checking anything since v0.1.0. Windows PowerShell 5.1 leaves `$PSScriptRoot` empty in the parameter defaults of an advanced script started with `-File`, which is how the launcher starts it. This was reproduced on build 26100, where the task reported exit code 1 on every run and could not reattach the disk. Upgrade the Windows scripts in place.
- Manage several dedicated disks. List them in a `Disks` array and mark extra fstab rows with `x-wsl-physical-disk`. Each extra mount point gets a `data-disk-propagate@` boot service. Flat v0.2 configurations, the `/data` row and the v0.2 unit keep working.
- Repair the disks that are attached when another one is missing, and report the missing one. A disk that fails its identity checks is never attached, and repair is skipped while its UUID is visible.
- `-Status` prints actionable checks: configuration, disk identity and state, the scheduled task's last result, the last unattended run, VBScript and the Linux side. `data-disk-propagate --status` reads fstab, attachment, ext4 errors, read-only mounts, free space, systemd units, bind sources, Docker's mount dependency and every session namespace.
- Unattended runs write `Mount-DockerDisk.log` and `Mount-DockerDisk.status.json`. Warnings on wsl.exe's stderr no longer abort a run. Disk identity is checked again after taking the disk offline.
- `Install.ps1` accepts several disks and mount points, previews the Linux changes and the task with `-WhatIf`, and takes a task name, folder and configuration path for tests. `setup.sh` gains `--dry-run` and staging under `DESTDIR`.
- Test recovery on real ext4 filesystems in loop devices, including a simulated restart, in private namespaces and in CI. The PowerShell tests use a stand-in `wsl.exe`.
- Time build, checkout, Git and Docker workloads with `tools/benchmark.sh`.

## v0.2.0

- Install and remove an elevated reconnect task and systemd helper with guided disk selection.
- Inspect attachment and session mounts with `-Status`.
- Review the migration guide, architecture diagram and read measurements before moving project or Docker data.
- Test repeated recovery, missing mounts and conflicts in an isolated fixture. A full WSL restart still requires a planned outage.

## v0.1.0

Manual installation, disk identity checks and mount namespace recovery.
