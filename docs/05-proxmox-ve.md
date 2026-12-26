# Proxmox VE native LXC (`pct`)

This backend runs the three unprivileged Debian 13 control-plane masters directly as Proxmox VE
containers (`lxc-pve` / `pct`), without installing `incus` on PVE hosts (which conflicts with
`pve-container` / `proxmox-ve`) and without wrapping Incus inside a QEMU VM.

## Configuration

Copy or edit `cluster.pve.env` and pass `LXDKUBE_ENV=./cluster.pve.env`:

```console
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube pve-init
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube create
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube prepare
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube preflight
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube bootstrap
LXDKUBE_ENV=./cluster.pve.env sudo -E ./lxdkube validate
```

## Differences from the Incus backend

1. **No `incus-init` on PVE hosts.** `lxdkube pve-init` installs `host/k8s-modules.conf` and
   `host/pve-sysctl.conf` across every unique host in `PVE_HOSTS`. `pve-sysctl.conf` pins the
   PVE-grade inotify limits (`65536` / `4194304` / `8388608`) in `90-lxdkube.conf` so they
   override nodes carrying `/usr/lib/sysctl.d/30-localsearch.conf` (`max_user_watches=65536`),
   and sets `net.netfilter.nf_conntrack_max = 524288`.
2. **No host-local `/boot` bind mount.** Instead of `pct set <CTID> -mp0 /boot,mp=/boot,ro=1`
   (which `pct migrate` rejects with `cannot migrate local bind mount point 'mp0'`), PVE
   `create` / `prepare` / `preflight` push the host's `/boot/config-$(uname -r)` into each
   container's `/boot`. This also avoids `safe_mount` rejection when `/boot/efi` is present and
   keeps the CT rootfs `rbd-cinder` migratable between PVE hosts.
3. **PVE kernel 7.0 + `lxcfs`.** `br_netfilter` is built into the kernel (`modules.builtin`),
   and `pct create --swap 0` sets `memory.swap.max = 0` on the outer container cgroup while
   exposing `SwapTotal: 0 kB` via `lxcfs`. `node/preflight.sh` accounts for both.
4. **Ceph RBD vs local NVMe (`ETCD_FSYNC_MAX_MS`).** Local NVMe meets the 10 ms etcd fsync
   threshold; shared Ceph RBD (`rbd-cinder`) typically measures 60–100 ms P99, so
   `cluster.pve.env` sets `ETCD_FSYNC_MAX_MS="150"` (set `0` for warn-only).
5. **Multi-host placement without `ha-manager`.** Distributing `PVE_HOSTS` across three nodes
   provides physical host fault tolerance without `ha-manager` migrating two masters onto one
   host or failing on host-local `/boot` mounts.
6. **Migrating a master between PVE hosts.** With rootfs on shared `rbd-cinder` and no local
   bind mount, an offline `pct migrate <CTID> <target>` (or `pct migrate --restart`) moves the
   CT without extra config edits. For host-failure relocation, add the CT to PVE HA:
   `ha-manager add ct:302 --state started --auto-rebalance 0 --failback 0 --max_relocate 2
   --max_restart 3`, and restrict it with a strict node-affinity rule such as
   `nodes rack05:2,rack02:1` so two masters are not placed on the same PVE node. Keep the
   remaining two masters running so etcd retains 2/3 quorum during the move.
