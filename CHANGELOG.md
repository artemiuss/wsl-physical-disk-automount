# Changelog

## v0.3.1

- An attached disk that cannot be mounted no longer stops the repair of the other disks. It is reported and left out of the sessions, and the run still fails.
- Each boot service judges only its own disk with `data-disk-propagate --service MOUNT_POINT`. When two disks were attached one after the other, the first disk's service failed and `--status` kept warning about it. Every disk now needs its own boot service enabled: `data-disk-propagate.service` for `/data` and a `data-disk-propagate@` instance for each other mount point. A disk without one waits for the Windows task.
- Upgrade the Linux side in this order: install the v0.3.1 helper first, then both unit files, then run `sudo systemctl daemon-reload`. The v0.3.1 units require the v0.3.1 helper. An older helper prints its usage and exits with code 1 on `--service`, so the boot services fail. With the old units the new helper still runs a full repair.
- Usage errors exit with code 2. `--service` with an empty mount point is refused instead of running a full repair.
- Accept nested bind targets from the same disk again, such as `/data/a` on `/srv/a` and `/data/b` on `/srv/a/b`. v0.2 accepted them and v0.3.0 refused them. Parents are mounted first whatever the fstab order, and a child hidden beneath its parent counts as missing. Another mount between the parent and the child, such as one at `/srv/a/x` below a child at `/srv/a/x/b`, is accepted. Nesting across disks is refused.
- After `wsl --mount` returns, wait up to five seconds for the partition to appear in `/dev/disk/by-uuid`. A disk that passed its identity checks no longer blocks the repair of the others when it fails to appear.
- Declining a `-Confirm` prompt records the run as not verified instead of successful.
- Leave processes in other user namespaces alone, such as sandboxes started from a WSL session.
- Reject a distro name, UUID or mount point with a trailing newline. `WSL_UTF8` is set only for each `wsl.exe` call and the caller's value is restored.
- `tools/benchmark.sh` works in a directory with spaces.
- Pass ShellCheck 0.9, 0.10 and 0.11. Correction to v0.3.0: every run except `-WhatIf` and `-Status` writes `Mount-DockerDisk.log` and `Mount-DockerDisk.status.json`, not only unattended runs.

## v0.3.0

- Fix scheduled runs, which could stop with exit code 1 before checking anything since v0.1.0. Windows PowerShell 5.1 leaves `$PSScriptRoot` empty in the parameter defaults of an advanced script started with `-File`, which is how the launcher starts it. This was reproduced on build 26100, where the task reported exit code 1 on every run and could not reattach the disk. Upgrade the Windows scripts in place.
- Manage several dedicated disks. List them in a `Disks` array and mark extra fstab rows with `x-wsl-physical-disk`. Each extra mount point gets a `data-disk-propagate@` boot service. Flat v0.2 configurations, the `/data` row and the v0.2 unit keep working.
- Repair the disks that are attached when another one is missing, and report the missing one. A disk that fails its identity checks is never attached, and repair is skipped while its UUID is visible.
- `-Status` prints actionable checks: configuration, disk identity and state, the scheduled task's last result, the last unattended run, VBScript and the Linux side. `data-disk-propagate --status` reads fstab, attachment, ext4 errors, read-only mounts, free space, systemd units, bind sources, Docker's mount dependency and every session namespace.
- Every run except `-WhatIf` and `-Status` writes `Mount-DockerDisk.log` and `Mount-DockerDisk.status.json`. Warnings on wsl.exe's stderr no longer abort a run. Disk identity is checked again after taking the disk offline.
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
