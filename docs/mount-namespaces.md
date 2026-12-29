# Why an attached disk can disappear

On the system that motivated this project, a Windows task launched WSL with administrator privileges. A regular terminal could see the block device but missed mounts that systemd created after the session mount namespaces diverged.

1. The Windows side checks the partition UUID before calling `wsl --mount … --bare`. Checking the exit status avoids parsing localized WSL messages.
2. The Linux helper starts the required systemd mount units if PID 1 is missing a mount. It reads the bind list from fstab.
3. A lock under `/run` serializes repairs by the task and the boot service. The helper examines WSL init's open namespace handles and live session processes. It visits each distinct mount namespace once.
4. In each namespace, `findmnt` checks the backing device, filesystem type and root. A bind target nested in another one must sit on that parent mount. Missing mounts are restored using fstab, parents first. A conflicting mount causes an error, and so does a mounted child that a parent would hide. No existing mount is forcibly detached.

The process names and namespace handles depend on WSL internals. Verify both launch modes after WSL updates. The helper cannot validate sessions it failed to discover.

### Read-only smoke test

Run `linux/data-disk-propagate --validate UUID:/data` with the UUID from the Windows configuration. A different UUID or mount point must fail. With the disk attached, `linux/data-disk-propagate --check` should succeed in each session. As root, `--status` lists every namespace it found and whether its mounts are complete, without changing anything. Running without arguments performs repairs. Disks that are attached are repaired even when another configured disk is missing or cannot be mounted. The boot services pass their mount point with `--service` and judge only that disk. Processes in another user namespace, such as sandboxes started from a session, are left alone.
