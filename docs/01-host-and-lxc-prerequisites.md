# Host and LXC prerequisites

What a Debian 13 host has to provide for an unprivileged container to run a Kubernetes
control plane, where each item lives, and what was measured. Everything here is applied by
`sudo ./lxdkube incus-init` and `sudo ./lxdkube create`, and checked by
`sudo ./lxdkube preflight`.

Measured on Debian 13 (trixie), kernel `6.12.115+deb13.1-cloud-arm64`, Incus 6.0.4 from the
Debian repository, containerd 2.4.3, runc 1.5.3, Kubernetes 1.37.4. The host was an arm64 VM.

## 1. The boundary in one table

A master is an **unprivileged** container: `root` inside it is an ordinary user on the host.
That is the whole point, and the source of every difference from a VM.

| The container cannot | So it is done | Where |
|---|---|---|
| load a kernel module | the host loads them at boot | `host/k8s-modules.conf` |
| change a global sysctl (inotify limits, `nf_conntrack_max`, `dmesg_restrict`) | the host sets them | `host/host-sysctl.conf` |
| give a pod sandbox `oom_score_adj -999` (needs `CAP_SYS_RESOURCE` on the host) | containerd stops trying | `node/containerd-config.toml` |
| load an AppArmor profile (needs `CAP_MAC_ADMIN`) | containerd runs without it | `node/containerd-config.toml` |
| size the conntrack table (needs `/sys/module/nf_conntrack/parameters/hashsize`) | kube-proxy leaves it alone, the host sizes it | `node/kubeadm-init.yaml.tmpl`, `host/host-sysctl.conf` |
| read the kernel configuration for kubeadm's `SystemVerification` | the host's `/boot` is mounted read-only | `host/k8s-cp-profile.yaml` |
| create `/dev/kmsg` in a way that survives a restart | it is a profile device | `host/k8s-cp-profile.yaml` |
| provide `/lib/modules`, which two DaemonSets bind-mount | an empty directory is created | `node/node.sh` |

What it **can** do, and therefore needs nothing for: mount overlayfs, program iptables in its
own network namespace, write the namespaced sysctls of `/proc/sys/net`, create cgroups below
its own, and load most kernel modules on demand. Each of these is proved below and by a check.

## 2. Kernel modules

`host/k8s-modules.conf` is installed as `/etc/modules-load.d/90-lxdkube.conf`. Each entry is
either mounted by containerd or has a rule from kube-proxy (iptables mode) or Calico pointing
at it. The counts are rules in one master of a freshly bootstrapped cluster, without
workloads; where test pods change the count, that number follows in parentheses.

| Entry | Used by | Measured |
|---|---|---|
| `overlay` | containerd: every pod rootfs | 48 overlay mounts in one master |
| `nf_tables`, `nft_compat` | iptables-nft, the iptables backend of Debian 13 | 117 IPv4 and 22 IPv6 rules: 30 `KUBE-*` chains, 27 `cali-*` chains |
| `xt_comment` | every rule carries a label | 111 (177) |
| `xt_tcpudp` | `-p tcp`, `-p udp` | 13 and 4 |
| `xt_mark` | `KUBE-MARK-MASQ`, Calico acceptance marks | 17 (29) |
| `xt_conntrack` | state matching, endpoint selection | 13 (25) |
| `xt_nat` | `DNAT` to service endpoints | 9 |
| `xt_addrtype` | local-address detection for NodePorts | 4 |
| `xt_statistic` | load-balancing probability | 5 |
| `xt_nfacct` | kube-proxy's counter for packets dropped as `INVALID` | 1 |
| `ipt_rpfilter` | Calico's reverse-path filter bypass | 1 |
| `xt_MASQUERADE` | pod egress | 3 |
| `ip_set`, `xt_set` | Calico network policy | 5 IP sets, 4 rules |
| `xt_multiport` | Calico port ranges of a workload | 0 (3) |
| `ipt_REJECT`, `ip6t_REJECT` | a Service without endpoints | 0 |
| `xt_REDIRECT` | hostPorts, NodePorts requested on 127.0.0.1 | 0 |
| `nf_conntrack`, `nf_nat`, `nf_conntrack_netlink` | connection tracking; netlink to read and flush it | 330 to 450 tracked connections per master |
| `ipip` | Calico: the `tunl0` device of every master | one device per master |
| `br_netfilter` | nothing on this cluster (see below) | 0 rules |

Dependencies are pulled in by `modprobe` and not listed: `x_tables`, `nft_chain_nat`,
`nf_defrag_ipv4` and `nf_defrag_ipv6`, `nf_reject_ipv4` and `nf_reject_ipv6`, `ip_set_hash_ip`
and `ip_set_hash_net`, `ip_tunnel` and `tunnel4`, `nfnetlink_acct`.

### On-demand loading, measured

A container cannot run `modprobe`, but the kernel loads a module when something first uses
it, even from inside an unprivileged container. To know which entries really need the host,
each one was triggered from a fresh unprivileged container on a host that had just booted,
with an `lsmod` diff on the host after every attempt:

| Trigger inside the container | Result | Modules that appeared |
|---|---|---|
| `iptables -t filter -N`, `ip6tables -t filter -N`, nat and raw tables | works | none left: `nf_tables`, `nft_compat` and the xtables base were already loaded, see below |
| `-m statistic`, `-m rpfilter` | works | `xt_statistic`, `ipt_rpfilter` |
| `ipset create`, then `-m set` | works | `ip_set`, `xt_set`, `ip_set_hash_ip`, `ip_set_hash_net` |
| `-j REDIRECT`, `-j DNAT` | works | `xt_REDIRECT`, `xt_nat` |
| `-j REJECT` in `iptables` and in `ip6tables` | works | `ipt_REJECT`, `nf_reject_ipv4`, `ip6t_REJECT`, `nf_reject_ipv6` |
| `nfacct add`, then `-m nfacct` | works | `nfnetlink_acct`, `xt_nfacct` |
| `conntrack -L` after a UDP flow | works | `nf_conntrack_netlink` |
| `ip link add type ipip` | works | `ipip`, `ip_tunnel`, `tunnel4` |
| `mount -t overlay` | works | `overlay` was already loaded |
| `iptables-legacy -t filter -N` | works | `iptable_mangle`, `iptable_raw` |
| `sysctl -w net.bridge.bridge-nf-call-iptables=1` | **fails**: `No such file or directory` | nothing |
| `sysctl -p /etc/sysctl.d/99-kubernetes.conf`, as the node preparation does | **fails**, exit status 1 | nothing |

Two conclusions:

* **`br_netfilter` is the one entry the host must load.** Nothing requests it, and without it
  the node's sysctl file cannot be applied, so the preparation of a master stops.
* Every other entry is also loaded on demand. The list is still loaded at boot, because that
  turns "the kernel happens to load it" into something the host preflight verifies before any
  master exists, and because Incus does not do it for you.

After a host reboot with the cluster configured, the modules of the list that were already
present when Incus started were `nf_conntrack`, `nf_nat`, `nf_tables`, `nft_compat`, `overlay`,
`xt_MASQUERADE`, `xt_addrtype`, `xt_comment`, `xt_conntrack`, `xt_mark`, `xt_multiport`,
`xt_nat` and `xt_tcpudp`, plus the legacy xtables base: Incus programs the firewall of its
bridge through iptables-nft (`iptables -S` on the host shows rules "generated for Incus network
incusbr0") and loads them itself. That is Incus's doing, not a reason to rely on it.

### The legacy xtables families are not in the list

`ip_tables`, `ip6_tables`, `iptable_filter`, `iptable_nat` and so on are needed only by
`iptables-legacy`. On this stack nothing programs them: the node preflight asserts that
`iptables` and `ip6tables` resolve to `xtables-nft-multi`, kube-proxy logs "Using iptables
Proxier", Calico logs `calicoMode="Auto" ... useNftables=false`, and the validation counts the
rules: 117 in the nf_tables tables of a fresh master, 0 in the legacy ones. While the legacy
modules are loaded, the kernel registers empty legacy tables in every network namespace, and
`iptables-nft-save` warns "iptables-legacy tables present". On an Incus host they are loaded
anyway (see above); the warning is noise.

### Why these modules and not the upstream list

The upstream profile has `linux.kernel_modules: ip_tables,ip6_tables,netlink_diag,nf_nat,
overlay`. Two entries belong to the legacy backend, `netlink_diag` is not used by anything
here (socket diagnostics), and `br_netfilter` is missing. `linux.kernel_modules` itself was
replaced because it ties a host resource to the start of a container: a module missing from
the kernel then aborts the start, and nothing checks it before the first master is created.

## 3. Sysctls

### On the host: `host/host-sysctl.conf`

Installed as `/etc/sysctl.d/90-lxdkube.conf`. These are global, so `/proc/sys` being
read-only inside the container is not a problem to solve but the reason to set them here.

| Sysctl | Value | Why |
|---|---|---|
| `fs.inotify.max_user_instances` | 8192 | The limit is per host UID and one master's kubelet, containerd and systemd alone exceed the stock 128. The Incus package ships 1024 in `10-incus-inotify.conf`; this file sorts after it and wins |
| `fs.inotify.max_user_watches` | 524288 | Same accounting, per host UID |
| `fs.inotify.max_queued_events` | 16384 | Events one instance may queue |
| `net.netfilter.nf_conntrack_max` | 524288 | See below |

`net.netfilter.nf_conntrack_max` is one limit for every network namespace on this kernel:
changing it on the host changed what a running master saw. A master cannot change it
(`Operation not permitted`), and kube-proxy's own sizing (32768 entries per CPU, at least
131072 per node) cannot be applied from inside the container either, because it has to write
`/sys/module/nf_conntrack/parameters/hashsize` first. The kube-proxy configuration therefore
leaves the sizing alone, and the host sets a value of four times kube-proxy's floor; the
kernel's default on the 12 GiB VM was 262144. An entry costs about 300 bytes, so a full table
is about 150 MiB per namespace.

The file only exists once `nf_conntrack` is loaded. `systemd-modules-load.service` runs
before `systemd-sysctl.service` (`After=systemd-modules-load.service` in its unit), so the
value survives a reboot by construction; `lxdkube validate post-reboot` checks that it did.

### In the master: `node/sysctl-99-kubernetes.conf`

```console
net.ipv4.ip_forward = 1
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
```

These are namespaced: `/proc/sys/net` is writable inside an unprivileged container that owns
its network namespace, and the kubelet would set `ip_forward` itself. The other `/proc/sys`
entries are read-only.

### Left alone: `kernel.dmesg_restrict`

Debian's default is `1`. Setting it to `0` would make `/dev/kmsg` readable from the masters,
at the price of handing every container on the host the kernel log of the host. See section 6.

## 4. cgroup v2

Nothing has to be configured: Debian 13 boots with the unified hierarchy, and LXC delegates.

* The host must run cgroup v2: `stat -fc %T /sys/fs/cgroup` prints `cgroup2fs`. The host
  preflight refuses cgroup v1, and so does this repository, untested there.
* The container gets the controllers `cpuset cpu io memory hugetlb pids rdma misc` at its
  cgroup root and may create groups below it: the node preflight creates one and removes it.
* `containerd.service` inside the master has `Delegate=yes`, so systemd there owns the subtree
  and runc can place every pod and shim in a scope: `kubepods.slice` with
  `kubepods-burstable.slice` and `kubepods-besteffort.slice`, and `system.slice` with
  `containerd.service` and `kubelet.service`. The kubelet (`cgroupDriver: systemd`) and runc
  (`SystemdCgroup = true`) agree on the driver, which is the one thing that must not be mixed.
* There is no swap: the profile sets `limits.memory.swap: "false"`, `/proc/swaps` is empty
  and `memory.swap.max` is 0, so the kubelet has nothing to fail on.
* kubeadm's `SystemVerification` requires `cpu`, `cpuset`, `memory` and `pids`, plus the v2
  equivalents of `devices` and `freezer`; the container has all of them. The node preflight
  asks for `cpu`, `cpuset`, `io`, `memory` and `pids`, the five a kubelet works with.

## 5. The profile

`host/k8s-cp-profile.yaml`, applied by `lxdkube create` and rendered with the values of
`cluster.env`.

```yaml
config:
  boot.autostart: "true"            # the master starts with the host: reboot-proof
  limits.cpu: "2"                   # the Node's capacity
  limits.memory: 4GiB
  limits.memory.swap: "false"
  security.idmap.isolated: "true"    # a private block of host UIDs per master
  security.nesting: "true"           # let containerd and runc create namespaces, cgroups and mounts
  security.privileged: "false"
devices:
  boot:    {type: disk, source: /boot, path: /boot, readonly: "true"}
  eth0:    {type: nic, name: eth0, network: incusbr0}
  kmsg:    {type: unix-char, source: /dev/kmsg, path: /dev/kmsg}
  root:    {type: disk, path: /, pool: pool0}
```

| Key or device | Reason |
|---|---|
| `boot.autostart` | Together with the static pods and the state on the container's root disk, this is what brings a master back after a host reboot |
| `security.privileged: "false"` | The default; written down so that nobody has to look |
| `security.idmap.isolated` | Each master maps its UIDs to its own range of 65536 host IDs (`0 1074331649 65536` instead of the shared `0 1074266113 1000000000`), so masters cannot read each other's files through host UIDs |
| `security.nesting` | Needed only for nested containers. Measured on and off: no difference in what the unprivileged master can do. It is kept because it costs nothing and a master may run build pods |
| `boot` | kubeadm's `SystemVerification` wants to read the kernel configuration, and Debian 13's kernel has no `CONFIG_IKCONFIG`: `/proc/config.gz` does not exist. `/boot/config-$(uname -r)` is the other place it looks |
| `eth0` plus a per-master `ipv4.address` | The address of a master is a reservation in the bridge's DHCP server, set with `incus config device override NAME eth0 ipv4.address=IP`. The host preflight refuses a plan in which the VIP or a master falls into the DHCP range |
| `kmsg` | A device node that is created by the runtime at every start, not by a script that can be forgotten |
| `root` | On the storage pool; `dir` and `btrfs` both work |

Not in the profile, deliberately: `linux.kernel_modules` (see section 2), the `raw.lxc` keys
of the upstream profile (`lxc.apparmor.profile=unconfined`, an empty `lxc.cap.drop`,
`lxc.cgroup.devices.allow=a`, `lxc.mount.auto=proc:rw sys:rw`): Incus accepts them without
complaint, and every one of them removes a boundary this repository keeps.

## 6. `/dev/kmsg`

The `kmsg` device provides `/dev/kmsg` in the master as `crw-rw---- root root 1, 11`. It is
re-created at every container start, which the `reboot` stage proves after each restart.

Whether root in the master may **read** it is a host decision: `kernel.dmesg_restrict`. With
Debian's default of `1` the read fails with `Operation not permitted`, and the node preflight
reports it as information, not as a failure:

```text
/dev/kmsg readable: no  (host kernel.dmesg_restrict=1; kubelet >= 1.37 starts without its OOM watcher when 'no')
```

The kubelet since 1.37 runs in a user namespace by default (the `KubeletInUserNamespace`
feature gate is in beta and on). It uses `/dev/kmsg` for its OOM watcher, which turns OOM
kills on the node into `SystemOOM` events. Without read access the kubelet starts and works;
it only does not report those events. The pods of a master are the control plane itself, and
an OOM kill of one is visible as a container restart, so the trade was made towards not
exposing the host's kernel log to the containers. To make the other choice:

```console
echo 'kernel.dmesg_restrict = 0' | sudo tee /etc/sysctl.d/90-lxdkube-dmesg.conf
sudo sysctl -q -p /etc/sysctl.d/90-lxdkube-dmesg.conf
sudo ./lxdkube preflight        # now reports: /dev/kmsg readable: yes
```

## 7. overlayfs or fuse-overlayfs

**overlayfs.** containerd 2.4 uses the `overlayfs` snapshotter by default and it works in the
unprivileged master: the kernel allows overlay mounts in a user namespace, and Incus's
unprivileged containers get one. Measured on a `dir` pool (ext4) and on a `btrfs` pool, 48
overlay mounts in a running master.

`fuse-overlayfs` is the fallback for where the kernel or the storage refuses overlay mounts:
a kernel older than 5.11, or a storage backend that cannot carry the `trusted.*` upper
directories. It costs a daemon in the container and a proxy in containerd, and it is slower.
It is not needed here, and nothing in this repository installs it.

The node preflight does not look at kernel versions to decide. It performs the mount itself,
in the directory where containerd keeps its snapshots, so it does exactly what the snapshotter
will do:

```console
mkdir -p /var/lib/containerd/.overlay-probe/{upper,work,mnt}
mount -t overlay overlay -o lowerdir=/usr,upperdir=/var/lib/containerd/.overlay-probe/upper,\
workdir=/var/lib/containerd/.overlay-probe/work /var/lib/containerd/.overlay-probe/mnt
```

`crictl info` then has to show the snapshotter containerd is actually using (the effective
value is also in `containerd config dump`):

```console
crictl info | jq '.config.containerd.snapshotter'      # "overlayfs"
```

## 8. Host, network and addresses

`lxdkube incus-init` creates the managed bridge and the storage pool, nothing else on the host
is touched.

| Object | Value from `cluster.env` |
|---|---|
| Bridge | `incusbr0`, `10.20.30.1/24`, NAT to the host's network, DHCP from `10.20.30.200` to `10.20.30.250`, no IPv6 |
| Storage pool | `pool0`: `dir` on `/var/lib/incus-lxdkube/pool0`, or `btrfs` on a block device or a loop file |
| VIP | `10.20.30.10` |
| Masters | `kcp1`, `kcp2`, `kcp3` at `10.20.30.11` to `.13` |

The masters reach the Internet through the bridge's NAT, and from there `registry.k8s.io`,
`ghcr.io` and `quay.io`; the node preflight probes all three.

The VIP and the masters share one subnet with the bridge and sit outside its DHCP range; the
host preflight verifies both, and that the VIP answers no ping before the cluster owns it.

The Incus package on Debian 13 creates no bridge and no storage pool by itself
(`incus admin init` is what usually does), so the names in `cluster.env` do not collide with
anything on a fresh host.

## 9. Stopping a master: systemd's stop timeout

`incus stop` hands the container to systemd, which stops all of its units at once: kubelet,
containerd and every pod container. On a master that includes etcd and the API server, and the
API server does not get through that on its own:

1. On `SIGTERM` the API server runs its pre-shutdown hooks. The first one writes to etcd.
2. Its etcd was signalled in the same instant, and stops serving at once.
3. The write never returns, so the hook never returns and the API server never exits.

Measured on a master stopped with systemd's defaults: every other process was gone after 3 s
(etcd needed up to 9 s), and systemd killed the API server when the stop timeout of its unit
expired, **91 s after the signal**. `MASTER_STOP_TIMEOUT` in `cluster.env` gives the systemd of
the master a shorter default; `lxdkube prepare` installs it:

```text
/etc/systemd/system.conf.d/20-lxdkube-stop-timeout.conf
[Manager]
DefaultTimeoutStopSec=20s
```

and the master stops in 21 s. Being killed costs the API server nothing: it keeps no state, and
the other two drop its address from the `kubernetes` Endpoints once its lease there has expired.
The node preflight proves that PID 1 runs with the value, and the `ha-vip` and `reboot` stages
measure the stop.

`lxdkube prepare` follows the file with `systemctl daemon-reexec`, which makes PID 1 read it at
once: the timeout holds from the master's first stop. Without that it would only apply after
the container's first restart, since a container is running when it is prepared. It
re-executes only when the file's content changed, and that is deliberate: a re-executed
systemd no longer knows the scopes of the containers that are already running, and at the
next stop it kills them without a `SIGTERM` (measured on a master with pods: the stop took
2 s and no container was signalled). Changing the value on a running cluster therefore costs
one stop without a `SIGTERM` per master: the first one after `lxdkube prepare`.

The timeout belongs to systemd, not to the pod. A pod's `terminationGracePeriodSeconds` plays
no part when systemd signals the containers itself, which is also why the kubelet's graceful
node shutdown (`shutdownGracePeriod`) cannot put the containers in order here. Do not set the
value below what etcd needs to stop.

## 10. Checked and found unnecessary

| Often prescribed for Kubernetes in LXC | Measured here |
|---|---|
| A privileged container | Not needed; everything below was measured unprivileged |
| `lxc.apparmor.profile=unconfined` | Not needed: AppArmor is disabled for pods inside containerd, which needs no host capability |
| fuse-overlayfs | Not needed on 6.12 (section 7) |
| `security.privileged=false` plus `raw.lxc` keys that hand back capabilities | Not needed |
| `--fail-swap-on=false` | Not needed: the master has no swap (section 4) |
| `modprobe` inside the master | Impossible and unnecessary (section 2) |
| `mknod /dev/kmsg` at boot | Replaced by a device (section 6) |
| A privileged pod for kube-vip | Not needed: the generated static pod runs with `NET_ADMIN` and `NET_RAW` and drops everything else |

## 11. By hand

```console
# on the host
grep -c . /etc/modules-load.d/90-lxdkube.conf                       # the module list is installed
for m in $(sed 's/#.*//' /etc/modules-load.d/90-lxdkube.conf); do grep -qw "$m" /proc/modules || echo "missing: $m"; done
sysctl net.netfilter.nf_conntrack_max fs.inotify.max_user_instances
stat -fc %T /sys/fs/cgroup                                            # cgroup2fs
incus network show incusbr0
incus storage show pool0

# inside a master: sudo incus exec kcp1 -- bash
cat /proc/self/uid_map                                                # container 0 is not host 0
cat /sys/fs/cgroup/cgroup.controllers
systemctl show -p Delegate --value containerd.service                 # yes
systemctl show -p DefaultTimeoutStopUSec --value                       # 20s
crictl info | jq '.config.containerd.runtimes.runc.options.SystemdCgroup'   # true
cat /proc/swaps                                                      # empty
ls -la /dev/kmsg
grep -qw overlay /proc/filesystems && echo "overlayfs available"
```
