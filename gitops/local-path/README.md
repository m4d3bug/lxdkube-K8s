# local-path

Installs Rancher local-path-provisioner v0.0.39 from its pinned upstream Kustomize base.
The default StorageClass provisions below `/opt/local-path-provisioner`, which is the worker's
200 GiB Ceph RBD data disk (`mp1`). No host-local directory is used.
