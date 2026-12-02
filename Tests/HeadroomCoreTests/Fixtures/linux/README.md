# Linux fixtures

Recorded on an Ubuntu 24.04 arm64 cloud VM (kernel 7.0, 16 vCPU, two Kind clusters running), except where noted.

- `proc/`: a /proc tree for the process sampler and the system files. Processes: init (1), kthreadd (2, a kernel
  thread), dockerd (1238), a containerd shim (1519), a Kind node's kubelet (2526, inside the node container's
  cgroup), systemd's `(sd-pam)` helper (6535, a comm with parentheses), and a `sleep 600` started by the recording
  user (779618, the only one whose `exe` and `io` were readable). Other users' `exe` links and `io` files can't be
  read, so they are absent here too.
- `snapshots/`: `stat`, `vmstat`, `meminfo` and `diskstats` read twice, one second apart.
- `sys/block/`: `loop0` and `nvme0n1` recorded; `sdb`, a removable USB disk, is synthesized. `device` is a symlink
  in sysfs and an empty file here, since only its presence matters.
- Synthesized, because a VM can't produce them: `pressure/` (memory warn and critical, CPU critical; the recorded,
  idle files are in `proc/pressure/`) and `power_supply/` (laptop batteries, chargers, a peripheral and a UPS,
  following the kernel's power_supply sysfs ABI).
