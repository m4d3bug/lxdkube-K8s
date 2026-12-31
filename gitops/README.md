# Core application GitOps

`bootstrap.sh` is the only imperative step: it installs Argo CD and applies
`root-application.yaml`. The root Application creates the child Applications in
`applications/`, which continuously reconcile the platform from Git.

## Applications

| Application | Source | Purpose |
|---|---|---|
| local-path | this repository + Rancher v0.0.39 | Dynamic PVCs under `/opt/local-path-provisioner` on each worker's 200 GiB RBD disk |
| metallb + metallb-config | MetalLB v0.16.2 + this repository | L2 service addresses `.21`, `.24`, `.25` |
| ingress-nginx | ingress-nginx controller v1.15.1 | HTTP ingress at `192.168.99.21` |
| monitoring | kube-prometheus-stack 96.11.0 + `monitoring/values.yaml` | Prometheus and Alertmanager |
| gitlab | GitLab chart 9.11.17 + `gitlab/values.yaml` | GitLab CE, Gitaly, PostgreSQL, Redis and Registry |
| awx-operator + awx | awx-operator 2.19.1 + `awx/awx.yaml` | AWX and its PostgreSQL/projects PVCs |
| openshift-console | this repository | OKD web console with a long-lived SA token |
| cloudflared | this repository | Cloudflare Tunnel connectors for `*.apps.lxc-k0s.m4d3bug.com` |
| olm-crds + olm | OLM v0.46.0 | Operator Lifecycle Manager, packageserver, and `operatorhubio-catalog` |
| olm-catalogs | this repository | Extensible directory for additional OLM `CatalogSource` manifests |
| cert-manager | OLM (`operatorhubio-catalog`, `stable`) | Certificate management Operator installed in `operators` |
| grafana-operator + grafana | OLM (`operatorhubio-catalog`, `v5`) + `grafana/` | Grafana and Prometheus datasource managed via CRs (`.24` + Ingress) |
| prometheus-operator + monitoring | OLM (`operatorhubio-catalog`, `beta`, Manual) + kube-prometheus-stack | OLM controls reconciliation; existing CRs, rules, exporters and PVCs remain |
| gitlab-operator | OLM (`operatorhubio-catalog`, `stable`, Automatic, OwnNamespace) | GitLab chart lifecycle operator installed in `gitlab` |

Edit values or manifests, commit and push to `pve-k0s`. Do not hand-edit live objects that Argo
CD owns; its automated self-heal will revert them.

## Secrets

No plaintext credentials are stored here. `bootstrap.sh` accepts:

- `ARGOCD_ADMIN_SECRET_FILE`: a YAML List or single-secret export used to preserve the Argo CD
  initial admin password (optional);
- `GITLAB_SECRETS_FILE`: an exported `gitlab` namespace Secret list containing
  `gitlab-object-storage` and `gitlab-registry-storage` (required). The object-store connection
  and registry config must point to a working S3 endpoint and their buckets must exist;
- `CREDENTIAL_FILE`: where a newly generated Grafana admin password is appended
  (default `/var/lib/lxc-k0s/gitops-credentials`);
- `CLOUDFLARED_TUNNEL_TOKEN_FILE`: a file containing the Cloudflare Tunnel token;
  stored as `cloudflared/cloudflared-token`.

A fresh site must supply its own S3 credentials and may omit the Argo CD admin export. GitLab
and AWX generate fresh database/admin secrets when old ones are not restored.

## Storage boundary

local-path gives Kubernetes dynamic PVC provisioning, but the runtime data path is the worker's
ext4 filesystem on a PVE-managed Ceph RBD volume. A PV stays with its worker node name; a PVE HA
move carries the worker CT and its data disk together. It is not a shared RWX filesystem.
