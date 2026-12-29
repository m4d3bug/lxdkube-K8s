# lxdkube-K8s: k0s on Proxmox VE LXC

A reproducible, human-readable homelab Kubernetes platform:

- three **controller-only k0s** nodes with embedded etcd;
- two k0s workers for GitLab, AWX, Argo CD and monitoring;
- unprivileged Debian 13 PVE LXC containers on shared `rbd-cinder`;
- keepalived control-plane VIP and node-local load balancing for konnectivity;
- Calico VXLAN, local-path PVCs on Ceph RBD data disks, MetalLB and ingress-nginx;
- PVE HA for every CT, with controllers and workers placed to survive a host failure.

The `pve-k0s` branch uses the native `pct` backend. It never installs Incus on a PVE host and
does not require a VM.

## Layout

| Name | CT ID | PVE host | Address | Size |
|---|---:|---|---|---|
| kcp1 | 301 | rack01 | 192.168.99.17 | 4 CPU, 6 GiB, 32 GiB root |
| kcp2 | 302 | rack02 | 192.168.99.18 | 4 CPU, 6 GiB, 32 GiB root |
| kcp3 | 303 | rack05 | 192.168.99.19 | 4 CPU, 6 GiB, 32 GiB root |
| kwk1 | 311 | rack05 | 192.168.99.15 | 10 CPU, 32 GiB, 32+200 GiB |
| kwk2 | 312 | rack02 | 192.168.99.16 | 10 CPU, 32 GiB, 32+200 GiB |

The API VIP is `192.168.99.20`. MetalLB assigns `.21` to ingress-nginx, `.24` to Grafana and
`.25` to GitLab SSH. Edit `cluster.pve.env` before using another network.

## Cold start

Run from `rack01` with root SSH access to the other PVE nodes:

```console
git clone -b lxc-k0s https://github.com/m4d3bug/lxdkube-K8s.git
cd lxdkube-K8s
export LXC_K0S_ENV=$PWD/cluster.pve.env
sudo -E ./lxc-k0s pve-init
sudo -E ./lxc-k0s create
sudo -E ./lxc-k0s prepare
sudo -E ./lxc-k0s preflight
sudo -E ./lxc-k0s bootstrap
sudo -E ./lxc-k0s create-workers
sudo -E ./lxc-k0s pve-ha
```

The host kubeconfig is `/var/lib/lxc-k0s/admin.conf`; do not merge it with an OKD kubeconfig.

Install the core application plane from Git:

```console
# On kcp1, or any admin workstation with kubectl:
GITLAB_SECRETS_FILE=/path/to/gitlab-secrets.yaml \
ARGOCD_ADMIN_SECRET_FILE=/path/to/argocd-initial-admin-secret.yaml \
  bash gitops/bootstrap.sh
```

`gitops/bootstrap.sh` installs Argo CD and one root Application. Argo CD then reconciles
local-path, MetalLB, ingress-nginx, monitoring, GitLab and AWX from `gitops/applications/`.
Secrets are deliberately not committed; see `gitops/README.md`.

## Reconcile an existing cluster

Every stage is safe to rerun. `create` and `create-workers` skip existing CTs, `bootstrap`
skips initialized controllers, and `pve-ha` reconciles the HA resources and rules. There is no
need to destroy a healthy cluster just to bring its configuration back in line with Git.

## Destructive rebuild

```console
sudo -E ./lxc-k0s destroy --yes
```

This removes all five CTs, their HA resources and **all root/data volumes**. Back up k0s,
GitLab/AWX data, application secrets and PVCs first. Without `--yes`, the command only prints
the targets and exits.

## Validation

```console
sudo -E ./lxc-k0s validate                 # disruptive: stops controllers
sudo -E ./lxc-k0s kubectl get nodes -o wide
```

The validation stages freeze etcd and stop/restart controllers. Do not run them on a busy
production cluster without a maintenance window.

## Repository map

- `cluster.pve.env`: addresses, CT placement, versions and resource sizes.
- `host/`, `lib/`, `node/`: PVE and k0s lifecycle.
- `validate/`: etcd, VIP, reboot and connectivity checks.
- `gitops/`: Argo CD bootstrap and human-readable core applications.
- `docs/05-proxmox-ve.md`: storage, migration and HA boundary conditions.
