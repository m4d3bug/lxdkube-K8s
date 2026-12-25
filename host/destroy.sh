#!/usr/bin/env bash
# lxdkube destroy -- delete the three masters, the profile and the generated bootstrap files.
# The host setup (Incus/PVE kernel modules, sysctls, bridge, storage pool) is left in place.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_incus

for name in "${NODE_NAMES[@]}"; do
    if node_exists "$name"; then
        info "deleting $name"
        node_delete "$name"
    fi
done
if ! is_pve && "$LXC" profile show k8s-cp >/dev/null 2>&1; then
    "$LXC" profile delete k8s-cp
fi
rm -f "$STATE"/kube-vip.yaml "$STATE"/admin.conf "$STATE"/ca.crt "$STATE"/calico*.yaml \
    "$STATE"/kustomization.yaml "$STATE"/kubeadm-init.yaml "$STATE"/kubeadm-join-*.yaml "$STATE"/node-*.env "$STATE"/*.log
ok "cluster removed; etcd data went with the containers. Host setup untouched."
