# Move Docker and Git data onto the SSD

This example covers Docker Engine running **inside Ubuntu** and a project tree at `/srv/projects`. Docker Desktop manages a separate data store. Inspect your setup first. Keep an independent backup and enough room to retain the original directories during verification.

## Plan a maintenance window

1. Check `docker info --format '{{.DockerRootDir}}'` and `findmnt -M /data`. Confirm the source disk and UUID with `lsblk -f`. Start with the dedicated SSD mounted at `/data` and no new binds. Never copy to an empty `/data` mount point on the root filesystem.
2. Stop agents, editors, build processes and containers. Stop the Docker socket and service. Check for nested mounts and active users before copying. Treat separately managed containerd storage as a separate migration.
3. Check `df -h /data` and `sudo du -shx /var/lib/docker /srv/projects`. Use new, empty destination directories. Run the example from a directory outside both trees.

```bash
sudo systemctl stop docker.socket docker.service
mountpoint -q /data || exit 1
sudo mkdir /data/docker /data/projects
sudo rsync -aHAXx --numeric-ids /var/lib/docker/ /data/docker/
sudo rsync -aHAXx --numeric-ids /srv/projects/ /data/projects/
sudo rsync -aHAXxnc --itemize-changes --numeric-ids /var/lib/docker/ /data/docker/
sudo rsync -aHAXxnc --itemize-changes --numeric-ids /srv/projects/ /data/projects/
```

Stop on any error or verification differences. The last two commands are checksum previews. Preserve the original paths for linked worktrees. If your repositories contain absolute paths elsewhere, check those too.

## Switch over

With writers still stopped, move the original trees aside to unique backup paths on their original filesystem. Create empty mount points at their old paths. Add just the two bind rows from [fstab.example](../examples/fstab.example), substituting your paths. Keep the existing UUID row. Use `sudo systemctl edit docker.service` to add the following dependency so Docker waits for its storage.

```ini
[Unit]
RequiresMountsFor=/var/lib/docker
```

```bash
sudo systemctl daemon-reload
sudo /usr/local/sbin/data-disk-propagate
sudo /usr/local/sbin/data-disk-propagate --check
findmnt -M /var/lib/docker
findmnt -M /srv/projects
```

Verify both paths reference the expected partition in regular and elevated sessions. Only then start Docker. Compare container names, volumes and images. Run `git status` and `git worktree list` in representative repositories. Keep the old data until an independent backup and a reconnect test have passed.

## Reconnect drill and rollback

During a planned outage, close all WSL workloads and stop Docker. From Windows, `wsl --shutdown` stops **every** distribution. Run `.\windows\Mount-DockerDisk.ps1` and then `.\windows\Mount-DockerDisk.ps1 -Status`. Confirm `Healthy: True` and resolve every `FAIL` line. Repeat the Linux checks above before starting writers. This drill is separate from the restart simulation on loop devices in `tests/integration.sh`.

For rollback, disable the scheduled reconnect task and stop writers. Remove only the newly added binds and service override. Reload systemd, stop the corresponding bind mount units and verify there are no active mounts at the old paths in any session. Preserve any new data separately. Move the original trees back into place, verify them, then restart services. Leave the SSD copy intact until recovery is confirmed.
