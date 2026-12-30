# Proxmox VE native LXC (`pct`)

This backend runs the three unprivileged Debian 13 control-plane masters directly as Proxmox VE
containers (`lxc-pve` / `pct`), without installing `incus` on PVE hosts (which conflicts with
`pve-container` / `proxmox-ve`) and without wrapping Incus inside a QEMU VM.

## Configuration

Copy or edit `cluster.pve.env` and pass `LXC_K0S_ENV=./cluster.pve.env`:

```console
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s pve-init
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s create
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s prepare
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s preflight
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s bootstrap
LXC_K0S_ENV=./cluster.pve.env sudo -E ./lxc-k0s validate
```

## Differences from the Incus backend

1. **No `incus-init` on PVE hosts.** `lxc-k0s pve-init` installs `host/k8s-modules.conf` and
   `host/pve-sysctl.conf` across every unique host in `PVE_HOSTS`. `pve-sysctl.conf` pins the
   PVE-grade inotify limits (`65536` / `4194304` / `8388608`) in `90-lxc-k0s.conf` so they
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
5. **Multi-host placement without auto-rebalance.** `PVE_HOSTS` are the initial create targets;
   `PVE_EXTRA_HOSTS` lists additional PVE nodes that `pve-init` and `preflight` prepare as HA
   relocation targets without changing initial placement. Making every PVE node eligible lets
   PVE HA recover a failed master on another host; combine it with a negative resource-affinity
   rule over `ct:301,ct:302,ct:303` so two masters are not placed on the same host.
6. **Migrating a master between PVE hosts.** With rootfs on shared `rbd-cinder` and no local
   bind mount, an offline `pct migrate <CTID> <target>` (or `pct migrate --restart`) moves the
   CT without extra config edits. PVE 9.2 still does not implement LXC live migration
   (`--online` is rejected with `lxc live migration is currently not implemented`). A planned
   reboot puts HA resources into `freeze` and starts them on the same node when it returns;
   hard failure/fencing triggers automatic relocation to another eligible node. To move a master
   before planned maintenance, run `ha-manager relocate <sid> <target>` explicitly. Keep the
   remaining two masters running so etcd retains 2/3 quorum during the move.

## Planned host maintenance

`drain-host` and `restore-host` orchestrate the HA resources registered by `pve-ha`; they do
not replace PVE HA or move arbitrary containers. Both default to a read-only dry-run. Add
`--yes` only after reviewing the source, targets, controller separation and memory checks.

```console
LXC_K0S_ENV=./cluster.pve.env ./lxc-k0s drain-host rack05
LXC_K0S_ENV=./cluster.pve.env ./lxc-k0s drain-host rack05 --yes
LXC_K0S_ENV=./cluster.pve.env ./lxc-k0s restore-host rack05
```

A drain handles `PVE_HA_EXTRA_CTIDS` first, then controllers, then workers. Controllers keep
at least two members available and never plan onto another controller's host. Worker targets
come from `PVE_WORKER_HOSTS`. Every move must reach `started`, and the script then checks the
API, all three etcd members, controller/worker readiness and workload pods. `bastion-ha`
additionally requires active nginx and an answering HTTP listener. Ceph must be `HEALTH_OK`
before execution when the `ceph` command is available. A failure stops the sequence and leaves
the completed moves recorded under `$STATE/ha-maintenance-*.tsv` for inspection or reversal.

`PVE_HA_EXTRA_CTIDS` registers existing critical CTs such as `ct:123` for HA maintenance only;
create and destroy never manage their lifecycle. Other CTs on the source are reported as
outside repository maintenance and deliberately left in place, including existing PVE HA
resources that are not listed in the repository configuration. HA placement is runtime state: a successful drain does
not rewrite `PVE_HOSTS` or force failback (`pve-ha` sets `failback=0`). New layouts may remain
in service. Node helpers and validation resolve CTs through PVE HA first, then fall back
to the creation layout, so relocated controllers and workers remain manageable. `restore-host` uses the last drain record and refuses unexpected placements.
