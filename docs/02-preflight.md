# Pre-flight

`sudo ./lxdkube preflight` proves, before kubeadm touches anything, that the host and every
master can run a control plane. It runs 18 checks on the host and 33 in each of the three
masters, returns a non-zero status if any of them fails, and `lxdkube bootstrap` runs it
again before it starts: nothing is created on a host or in a master that fails a check.

The principle: every check performs the real operation instead of looking at a version number
or a kernel document. Where a failure is possible, the kernel's own error message is shown.

```console
sudo ./lxdkube preflight
```

```text
host: Debian GNU/Linux 13 (trixie), kernel 6.12.115+deb13.1-cloud-arm64, 6.0.4
  PASS  Debian 13 host
  PASS  cgroup v2 (unified hierarchy)
  PASS  kernel config for kubeadm SystemVerification
  PASS  kernel modules exist on host (24 names from host/k8s-modules.conf)
  PASS  they are loaded at every boot (/etc/modules-load.d/90-lxdkube.conf matches)
  PASS  host sysctls persist across reboots (/etc/sysctl.d/90-lxdkube.conf matches)
  PASS  fs.inotify.max_user_instances >= 8192
  PASS  fs.inotify.max_user_watches >= 524288
  PASS  net.netfilter.nf_conntrack_max >= 131072 (524288)
  [..]   time synchronisation service: yes (NTP), timedatectl says synchronized: yes
  PASS  host clock is within 60 s of https://deb.debian.org/ (kubeadm issues certificates with it)
  PASS  container manager daemon reachable
  PASS  bridge incusbr0 exists
  PASS    address is 10.20.30.1/24
  PASS  VIP and master IPs avoid the DHCP range and the bridge
  PASS  VIP 10.20.30.10 is free
  PASS  storage pool pool0 exists
  PASS    >= 30 GiB free
  PASS  host has >= 6 CPUs and >= 7168 MiB RAM
  18 passed, 0 failed
```

## 1. The host: 18 checks

| Check | What fails it, and what that means |
|---|---|
| Debian 13 host | Everything below was measured on trixie |
| cgroup v2 (`/sys/fs/cgroup` is `cgroup2fs`) | A host booted with `systemd.unified_cgroup_hierarchy=0` |
| Kernel config for kubeadm `SystemVerification` | No `/boot/config-$(uname -r)` **and** `SystemVerification` not in `IGNORE_PREFLIGHT_ERRORS`. The profile exposes the host's `/boot`, so the file only has to exist here |
| Kernel modules exist (24 names) | One is missing from the running kernel: `modprobe -b NAME` fails. Checked before any master exists |
| The module list is loaded at every boot | `/etc/modules-load.d/90-lxdkube.conf` is missing or differs from `host/k8s-modules.conf`: run `lxdkube incus-init` |
| The host sysctls persist across reboots | Same for `/etc/sysctl.d/90-lxdkube.conf` |
| `fs.inotify.max_user_instances >= 8192`, `max_user_watches >= 524288` | Someone lowered them |
| `net.netfilter.nf_conntrack_max >= 131072` | kube-proxy's floor per node, and the masters cannot raise it |
| Host clock within 60 s of `https://deb.debian.org/` | The clock is wrong; kubeadm would issue certificates with it |
| Container manager daemon reachable | `incus storage list` fails: `lxdkube incus-init`, or the daemon is down |
| Bridge exists, with the planned address | `lxdkube incus-init`, or the bridge is in use by something else |
| VIP and master IPs avoid the DHCP range and the bridge address | A planning error in `cluster.env`, before it becomes a duplicate address |
| VIP is free | `VIP` answers a ping and the cluster does not exist yet: another host owns the address |
| Storage pool exists, 30 GiB free | `lxdkube incus-init`, or the disk is full |
| Host has 3 × `MASTER_CPU` CPUs and 3 × 2048 + 1024 MiB RAM | The kubeadm minimum per control plane, plus the host |

Two of these deserve their reason:

**The clock is compared with a reference, not with `timedatectl`.** On a freshly booted VM
whose NTP server was reached only intermittently, `timedatectl` reported `NTPSynchronized=no`
although the first synchronisation had happened: the flag flips whenever a poll times out. The
property that matters is that the absolute time is right, because kubeadm issues certificates
with it and external clients validate them. So the check takes the `Date` header of an HTTPS
answer as the reference and demands less than 60 s of difference. How the host keeps time is
then its own business, and `timedatectl`'s state is printed for information.

**The installed files are compared with the repository.** The module list and the sysctl file
are installed by `incus-init` as copies. The check runs `cmp` against the files in this
checkout, so an edited list cannot silently differ from what the host loads at boot.

## 2. The masters: 33 checks each

All three masters are checked in parallel. A master that kubeadm already initialised is
skipped.

### LXC and kernel boundary

```text
  PASS  unprivileged container (root maps to an unprivileged host UID)
  PASS  /dev/kmsg present (profile device: survives restarts and host reboots)
  [..]   /dev/kmsg readable: no  (host kernel.dmesg_restrict=1; kubelet >= 1.37 starts without its OOM watcher when 'no')
  PASS  nf_tables, overlay, br_netfilter, nf_conntrack are loaded on the host
  PASS  native overlayfs mounts (fuse-overlayfs is not needed)
  PASS  /proc/sys/net is writable (namespaced sysctls)
```

| Check | How |
|---|---|
| Unprivileged | The first field of `/proc/self/uid_map` is not the host's root |
| `/dev/kmsg` present, readable | `-c /dev/kmsg`; readability is reported, not required (see the document on prerequisites) |
| Modules loaded on the host | `grep -qw NAME /proc/modules` for the four a missing one would break silently later |
| Native overlayfs | `mount -t overlay` right where containerd keeps its snapshots, then `umount` |
| `/proc/sys/net` writable | Writes the current value of a sysctl back |

### cgroup v2

```text
  PASS  unified hierarchy
  PASS  cpu, cpuset, io, memory, pids controllers delegated to the container
  PASS  sub-cgroups can be created under the container root
  PASS  systemd delegates the containerd unit
  PASS  no swap for the kubelet (/proc/swaps empty, memory.swap.max = 0)
  PASS  systemd stops a unit after 20s at most (so a master stops within it)
```

`/sys/fs/cgroup/cgroup.controllers` must contain the five controllers; `mkdir` and `rmdir`
under `/sys/fs/cgroup` must work; `systemctl show -p Delegate --value containerd.service`
must print `yes`.

The last check reads the stop timeout PID 1 runs with (`systemctl show -p
DefaultTimeoutStopUSec --value`) and wants `MASTER_STOP_TIMEOUT` from `cluster.env`. That
timeout bounds `incus stop` of a master: when it expires, systemd kills what has not stopped,
and the API server never stops on its own while the etcd beside it is stopping (the
[prerequisites document](01-host-and-lxc-prerequisites.md#9-stopping-a-master-systemds-stop-timeout),
section 9). `lxdkube prepare` installs the value, so a master that fails this check has a
`cluster.env` that changed after it was prepared; the check says so.

### Container runtime: `crictl` and cgroups

```text
  PASS  containerd is active
  PASS  containerd v2.4.3 is 2.x (kubelet 1.38 drops 1.x)
  PASS  CRI answers over the containerd socket (crictl)
  PASS  cgroup driver is systemd (SystemdCgroup = true)
  PASS  snapshotter is overlayfs
  PASS  containerd + runc create and destroy a pod sandbox
```

The decisive one is the last. It creates a real pod sandbox through `crictl runp`, with a
temporary CNI configuration (loopback plus a point-to-point veth with link-local addresses,
so that nothing is left in the master's network namespace), and removes it again. That single
operation goes through everything a static pod needs: runc, the `oom_score_adj` write,
AppArmor, an overlayfs rootfs, a systemd scope for the cgroup and a network namespace. If the
container lacks a right, runc's message is the check's output:

```text
runc create failed: ... nsexec[...]: failed to update /proc/self/oom_score_adj: Permission denied
```

By hand:

```console
crictl info | jq '.config.containerd.runtimes.runc.options.SystemdCgroup'   # true
crictl info | jq '.config.containerd.snapshotter'                            # "overlayfs"
containerd config dump | grep -A1 "io.containerd.cri.v1.images'\]"            # snapshotter = 'overlayfs'
```

The value that counts is the one in `containerd config dump`: that is the configuration
containerd runs with, not the file it was given.

The temporary CNI configuration is removed on every exit path, including a failure of the
probe, and `lxdkube bootstrap` removes any copy it finds. A leftover would be picked up by
the kubelet, which runs whatever it finds first in `/etc/cni/net.d`, and the pods of the
bootstrap would get link-local addresses. That happened once while this probe was being
written, and it is the reason the trap exists.

### Network stack: iptables and nftables

```text
  PASS  net.ipv4.ip_forward = 1
  PASS  net.bridge.bridge-nf-call-iptables = 1
  [..]   iptables -> /usr/sbin/xtables-nft-multi, ip6tables -> /usr/sbin/xtables-nft-multi
  PASS  iptables and ip6tables resolve to xtables-nft-multi (the backend host/k8s-modules.conf is for)
  PASS  IPv4+IPv6 filter/nat/mangle/raw rules with the matches kube-proxy and Calico use
  PASS  conntrack tracks a flow and is readable over netlink
  PASS  registry.k8s.io reachable
  PASS  ghcr.io reachable (kube-vip)
  PASS  quay.io reachable (Calico)
```

Debian 13's `iptables` is the nf_tables backend, and kube-proxy and Calico both use it. The
check asserts the backend (`readlink -f` of both binaries) because the kernel module list on
the host is made for it, then installs one rule per match and target that the two components
use, in both families and in all four tables, and removes them:

```console
iptables  -t nat    -N LXDKUBE_PREFLIGHT          # and filter, mangle, raw; same with ip6tables
iptables  -t nat    -A LXDKUBE_PREFLIGHT -m comment --comment lxdkube -m mark --mark 0x2000 -j MASQUERADE
iptables  -t nat    -A LXDKUBE_PREFLIGHT -p tcp -m statistic --mode random --probability 0.5 -j REDIRECT --to-ports 6443
iptables  -t nat    -A LXDKUBE_PREFLIGHT -p tcp -m comment --comment lxdkube -j DNAT --to-destination <node IP>:6443
iptables  -t filter -A LXDKUBE_PREFLIGHT -p tcp -m conntrack --ctstate NEW -m multiport --dports 80,443 -m addrtype --dst-type LOCAL -j REJECT
iptables  -t raw    -A LXDKUBE_PREFLIGHT -m set --match-set lxdkube-preflight src -j MARK --set-xmark 0x1/0x1
```

A module that the kernel does not have is rejected here, with iptables' own message, before
kube-proxy has to find out.

Connection tracking is attached to a network namespace only once a rule needs it, so the
next check installs a `conntrack` rule, sends one UDP packet to the gateway and looks the
flow up over netlink, which is how kube-proxy and `conntrack(8)` read the table:

```console
conntrack -L -p udp --dport 16666
```

Once the cluster exists, the `connectivity` stage checks the other half of this: that
kube-proxy's and Calico's rules exist and that none of them is in the legacy xtables tables,
which is what a split between two backends looks like.

### Capacity and storage, including the etcd fsync check

```text
  PASS  >= 2 CPUs
  PASS  >= 1700 MiB RAM (4096 MiB)
  PASS  >= 10 GiB free under /var/lib
  PASS  etcd fsync on /var/lib/etcd: 99th percentile 0.88064 ms (etcd logs 'slow fsync' above 10 ms)
  PASS  /lib/modules exists (kube-proxy and calico-node bind-mount it; runc needs the source)
```

The fsync check is the one from the Kubernetes document on operating etcd: 22 MiB written in
2300-byte blocks, each write followed by `fdatasync`. The 99th percentile of the sync latency
is what etcd feels on every commit.

```console
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/var/lib/etcd --size=22m --bs=2300 \
    --name=etcd-fsync-check --output-format=json \
  | jq '.jobs[0].sync.lat_ns.percentile."99.000000" / 1000000'     # milliseconds
```

The limit is 10 ms: above it etcd logs "slow fdatasync" and warns about "apply request took
too long", and the leader can lose its lease. Measured on the lab VM, on a `dir` pool on the
VM's virtual disk: 0.87 to 0.89 ms on the three masters of a fresh cluster. The number
belongs to the storage under the container, which is why the check runs inside the master
and not on the host.

`/lib/modules` does not exist in a container, because a container has no kernel. kube-proxy
and calico-node bind-mount it as a hostPath without a type, so the kubelet does not create it,
and runc refuses to start a container whose bind-mount source is missing (measured with
runc 1.5.3: `error mounting "/lib/modules" to rootfs at "/lib/modules": ... stat
/lib/modules: no such file or directory`). `lxdkube prepare` creates the empty directory; the
check sees that it survived.

### Kubernetes packages

```text
  PASS  kubelet, kubeadm, kubectl are 1.37.4
  PASS  containerd.io, kubelet, kubeadm, kubectl are held (no accidental upgrades)
  PASS  kubeadm init preflight passes
```

The last one is kubeadm's own, `kubeadm init phase preflight`, run against a configuration
with the same `ignorePreflightErrors` as the real init.

## 3. What the preflight is up against

Three failures are specific to an unprivileged container. All three were hit while this
repository was built, and each one stops the bootstrap somewhere later and less obvious than
the preflight.

| Symptom at bootstrap | Cause | Fix, applied by |
|---|---|---|
| `kubeadm init` stops at "could not bootstrap the admin user"; the kubelet log shows static pods failing with `nsexec: failed to update /proc/self/oom_score_adj: Permission denied` | The CRI gives every pod sandbox `oom_score_adj -999`; lowering it needs `CAP_SYS_RESOURCE` on the host. Loading the default AppArmor profile needs `CAP_MAC_ADMIN` | `restrict_oom_score_adj = true` and `disable_apparmor = true` in `node/containerd-config.toml`; proved by the sandbox check |
| kube-proxy crashes: `could not set conntrack parameters from kube-proxy configuration: open /sys/module/nf_conntrack/parameters/hashsize: permission denied`; Calico then times out installing its CNI | kube-proxy sizes the conntrack table of the node and starts by reading a module parameter under `/sys` | `conntrack: {maxPerCore: 0, min: 0}` in the kubeadm file; the host sizes the table |
| Pods fail to start with `error mounting "/lib/modules" to rootfs at "/lib/modules"` | The bind-mount source is missing in the container | `install -d /lib/modules` in `lxdkube prepare` |

And one that is kubeadm's: without the host's `/boot`, `kubeadm init` fails its
`SystemVerification` check with "failed to parse kernel config", because Debian 13's kernel has
no `CONFIG_IKCONFIG` and there is no `/proc/config.gz`. With the `boot` device of the profile
the check passes; that was the only check of kubeadm's that failed in an unprepared container,
which is why `IGNORE_PREFLIGHT_ERRORS` is empty.

## 4. On a fresh host

Two things happened on freshly created VMs and nowhere else. Both are network trouble at the
worst moment, the first download, and neither is caused by the cluster.

* `apt-get` grew to 11.87 GiB of memory in one of three first installs and was killed by the
  OOM killer (`Out of memory: Killed process (apt-get)`). The same command finished in 60 s
  with 86 MiB the next time. apt's downloads are retried (`Acquire::Retries=5`), which covers
  broken downloads; if apt itself is killed, run the stage again: every stage is idempotent.
* A DNS lookup of `images.linuxcontainers.org` failed once (`no such host`) while Incus fetched
  the image. The image server is retried as well.
