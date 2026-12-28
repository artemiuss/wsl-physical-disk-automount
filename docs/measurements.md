# Storage measurements from one WSL2 workstation

The project and Docker directories on the data drive occupied **25.64 GiB** in total (27,533,582,336 allocated bytes). These files now live outside the distribution's virtual disk. This figure measures the current footprint. Actual space returned to Windows depends on the original allocation and subsequent compaction.

| Mounted filesystem | Run 1 | Run 2 | Run 3 | Median |
| --- | ---: | ---: | ---: | ---: |
| Distribution root | 4,274 | 4,313 | 4,372 | 4,313 MB/s |
| Dedicated SSD | 500 | 507 | 498 | 500 MB/s |

Each run used `hdparm --direct -t` against the block device reported by `findmnt -no SOURCE -M` for the selected mount. The table shows sequential read throughput as reported inside WSL. Host caching, virtualization and different hardware affect these numbers. No write benchmark was performed.

The dedicated drive was slower on this machine. The reason to use it was to keep high-volume writes away from the VHDX while agents worked. These measurements do not predict build time, random I/O performance or how much compaction would save on another system.

To measure your own footprint, check the mounts first. Then run `sudo du -sxB1 /data/docker /data/projects`, adapting the paths to your layout. Avoid counting the same trees via their bind targets.
