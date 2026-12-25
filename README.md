# lxdkube-K8s

A three-master, highly available Kubernetes control plane in **unprivileged Debian 13 LXC
containers**, built from declarative configuration and **verified against failure and reboot**:
a three-member etcd, an ARP virtual IP that follows the surviving masters, Calico, containerd
2.x, and one command per stage.

It is a rewrite of [Selvamraju007/lxdkube-K8s](https://github.com/Selvamraju007/lxdkube-K8s),
which places one master and two workers in CentOS 7 containers, runs Docker and kubeadm with
command-line flags, and labels itself "for development purpose and not recommended for
Production use". None of its scripts survive here.

Scope is the control plane, the CNI and the VIP. No ingress, no storage class, no monitoring.

## What changed against the upstream repository

| | upstream | this repository |
|---|---|---|
| Control plane | 1 master and 2 workers | 3 masters, stacked etcd: one master can fail |
| API endpoint | the master's own address | a virtual IP held by kube-vip, leader-elected |
| Container | CentOS 7 (end of life June 2024), `security.privileged: true`, AppArmor unconfined, no capability dropped | Debian 13, unprivileged, a private UID range per master |
| Runtime | Docker 19.03, which the kubelet stopped supporting in 1.24 | containerd 2.4, `SystemdCgroup = true` |
| Kubernetes | 1.17.1 | 1.37.4, every package pinned and held |
| Preflight | `--ignore-preflight-errors=all` | no override at all, plus 18 host and 33 node checks of its own |
| Configuration | kubeadm on the command line | kubeadm `v1beta4` YAML: init, join, kubelet, kube-proxy |
| `/dev/kmsg` | `mknod` in `rc.local` | a profile device, present after every container restart and host reboot |
| Kernel modules | 5 names in the profile, a missing one aborts the container start | a host `modules-load.d` file, each entry evidenced, checked by the host preflight |
| Access | SSH with a shared root password | `incus exec` from the host: no SSH, no shared secret |
| Proof | `kubectl get nodes` | 84 checks in four stages that freeze etcd, stop masters and restart every one of them, plus 14 after a host reboot |

## Quick start

You need a Debian 13 host with cgroup v2, root access, at least 6 CPUs, 7 GiB of RAM and
30 GiB of free disk, and direct access to `deb.debian.org`, `download.docker.com`,
`pkgs.k8s.io`, `registry.k8s.io`, `ghcr.io`, `quay.io` and `images.linuxcontainers.org`.

```console
git clone https://github.com/m4d3bug/lxdkube-K8s.git
cd lxdkube-K8s
$EDITOR cluster.env            # addresses, names, versions: everything is in this one file
sudo ./lxdkube incus-init      # once per host: Incus, kernel modules, sysctls, bridge, storage pool
sudo ./lxdkube create          # the three masters, from the profile in host/
sudo ./lxdkube prepare         # containerd 2.x, kubelet, kubeadm, kubectl inside each master
sudo ./lxdkube preflight       # 18 checks on the host, 33 in every master; stops on any failure
sudo ./lxdkube bootstrap       # kubeadm init, kube-vip, kubeadm join, Calico
sudo ./lxdkube validate        # etcd, ha-vip, reboot, connectivity: stops masters and freezes etcd
sudo ./lxdkube kubectl get nodes -o wide
```

The kubeconfig of the cluster is `/var/lib/lxdkube/admin.conf`; it points at the VIP. Every
stage can be run again: each one skips the work whose result already exists. `sudo ./lxdkube
destroy` removes the three masters and the profile, and leaves the host as it is.

## What the validation measured

In one run on a freshly created Debian 13 VM (arm64, 8 vCPUs, 12 GiB), from `incus-init`
through `bootstrap` and all five validation stages: every stage passed, 84 checks in the four
default stages and 14 after the host reboot. The output of each stage, the commands to run by
hand and the limits of each number are in
[docs/04-failure-and-reboot-validation.md](docs/04-failure-and-reboot-validation.md).

| Property | Measurement |
|---|---|
| etcd keeps quorum without its leader | The leader's etcd frozen for 40 s: the two survivors elect a new leader in 2.4 s and commit a write while the old one is still frozen |
| The VIP leaves a master whose etcd is frozen | The API is unreachable for 23.1 s |
| The VIP leaves a master that is stopped | Unreachable for 20.6 s after a graceful `incus stop`, 16.3 s after a forced one |
| A stopped master comes back | A full member again 50 to 54 s after `incus start` |
| Every master restarted in turn | `incus restart` returns after 21 s; the master is a full member again 73 to 77 s after the restart began; the API through the VIP was unreachable only while its holder was the one restarted: 16.6 s |
| Host reboot | All three masters are full members again 70 s after the kernel started, without anyone touching them |
| Pod to pod across masters, ClusterIP, DNS | 6 of 6 directions, 30 requests spread over 3 pods, every DNS case |

`sudo ./lxdkube validate` takes about 7 minutes.

## Limits, stated up front

* **Every failover interrupts the API for about 20 s.** kube-vip moves the address when its
  15 s leader lease has expired, not when something is unhealthy. Clients have to retry;
  kubelets, controllers and `kubectl` do. Measured 16 to 23 s in every run but one (4.1 s,
  when the stopping holder managed to release its lease), whichever way the holder failed.
* **A master is stopped by force after 20 s.** `incus stop` makes systemd signal every
  container of the master at once. The API server cannot finish while the etcd beside it
  stops, so `MASTER_STOP_TIMEOUT` bounds the stop: 21 s measured, against 91 s with systemd's
  default. What has not exited by then is killed, the API server included; it keeps no state.
* **Pods get no orderly shutdown from a master stop.** systemd signals all containers at
  once, so `terminationGracePeriodSeconds` plays no part. A workload that needs one has to
  arrange it before the master is stopped.
* **One host.** The three masters protect against a failing master, container or process. They
  do not protect against the host: it is the single point of failure, and a host reboot is an
  outage of about a minute.
* **Tested on one platform.** Debian 13, kernel 6.12, Incus 6.0.4, arm64, and the timings
  above come from a VM. LXD and amd64 are untested.
* **One subnet.** Calico's IP-in-IP pool is `CrossSubnet`, so the masters talk to each other
  unencapsulated. Encapsulation is configured but was not exercised.

## Layout

```
cluster.env                  parameters, the only file to edit
lxdkube                      the entry point
host/                        runs on the host
  k8s-cp-profile.yaml        the LXC profile of a master
  k8s-modules.conf           kernel modules -> /etc/modules-load.d/90-lxdkube.conf
  host-sysctl.conf           host sysctls -> /etc/sysctl.d/90-lxdkube.conf
  incus-init.sh create-masters.sh node-prepare.sh preflight-host.sh preflight.sh
  bootstrap.sh destroy.sh
lib/                         shared helpers
node/                        runs inside every master
  node.sh                    package installation and configuration
  preflight.sh               the 33 node checks
  containerd-config.toml sysctl-99-kubernetes.conf
  kubeadm-init.yaml.tmpl kubeadm-join.yaml.tmpl
cni/calico/                  the Calico overlay
validate/                    validate.sh, lib.sh, netcheck.yaml (the test pods)
docs/
```

## Documentation

1. [Host and LXC prerequisites](docs/01-host-and-lxc-prerequisites.md): kernel modules, sysctls,
   cgroup v2, the profile, `/dev/kmsg`, overlayfs against fuse-overlayfs.
2. [Pre-flight](docs/02-preflight.md): the 51 checks, the `fio` etcd fsync check, the
   iptables and `crictl` checks, and the three LXC failures they were built to catch.
3. [Declarative bootstrap](docs/03-declarative-bootstrap.md): the kubeadm `v1beta4` files, the
   only preflight override that can ever be needed, kube-vip, Calico, what persists where.
4. [Failure and reboot validation](docs/04-failure-and-reboot-validation.md): what each stage
   does, the commands to run by hand, the measurements and what they do not prove.
5. [Proxmox VE native LXC](docs/05-proxmox-ve.md): running the 3-master control plane directly
   on PVE via `pct` (`cluster.pve.env`, `lxdkube pve-init`), without Incus or VMs.
