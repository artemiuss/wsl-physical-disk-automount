# Storage measurements from one WSL2 workstation

The project and Docker directories on the data drive occupied **25.64 GiB** in total (27,533,582,336 allocated bytes). These files now live outside the distribution's virtual disk. This figure measures the current footprint. Actual space returned to Windows depends on the original allocation and subsequent compaction.

| Mounted filesystem | Run 1 | Run 2 | Run 3 | Median |
| --- | ---: | ---: | ---: | ---: |
| Distribution root | 4,274 | 4,313 | 4,372 | 4,313 MB/s |
| Dedicated SSD | 500 | 507 | 498 | 500 MB/s |

Each run used `hdparm --direct -t` against the block device reported by `findmnt -no SOURCE -M` for the selected mount. The table shows sequential read throughput as reported inside WSL. Host caching, virtualization and different hardware affect these numbers. No write benchmark was performed.

The dedicated drive was slower on this machine. The reason to use it was to keep high-volume writes away from the VHDX while agents worked. These measurements do not predict build time, random I/O performance or how much compaction would save on another system.

## Measure your own workloads

`tools/benchmark.sh` times file-heavy developer work in one directory: creating 20,000 small files, `git add` and `commit`, `git status`, a full `git clone` with checkout, a `tar` copy, a parallel C build, 4 KiB writes with `O_DSYNC`, direct sequential I/O and deleting it all. It prints the median of three runs in milliseconds, with the kernel, CPU count and the device behind the directory. Run it with the same options on both filesystems:

```sh
bash tools/benchmark.sh ~/benchmark-scratch
bash tools/benchmark.sh /data/benchmark-scratch
```

Close other heavy workloads first. Results from different machines, drive models or cache states are not comparable. Each run writes roughly 1 GiB with the defaults. On the distribution root that can grow `ext4.vhdx` by up to the total written, and Windows gets the space back only after compaction. `--docker` adds a `docker build` that copies the small files into an image under Docker's current data root. Run it before and after moving the data root to compare. It leaves build cache entries behind. Remove them with `docker builder prune` if you no longer need them.

No timings from this script are published yet. They will be added here with the hardware and conditions of each run.

## Measure the footprint

To measure your own footprint, check the mounts first. Then run `sudo du -sxB1 /data/docker /data/projects`, adapting the paths to your layout. Avoid counting the same trees via their bind targets.
