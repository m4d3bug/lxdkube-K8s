#!/usr/bin/env bash
# lxdkube destroy --yes -- remove the controllers, workers and their PVE HA resources.
# This destroys the RBD root and data volumes. Host modules/sysctls stay in place.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus

if [ "${1:-}" != --yes ]; then
    printf 'destroy removes these CTs and ALL their disks:\n' >&2
    if is_pve; then
        printf '  %s\n' "${PVE_CTIDS[@]}" ${PVE_WORKER_CTIDS[@]+"${PVE_WORKER_CTIDS[@]}"} >&2
    else
        printf '  %s\n' "${NODE_NAMES[@]}" ${WORKER_NAMES[@]+"${WORKER_NAMES[@]}"} >&2
    fi
    die "re-run as 'lxdkube destroy --yes' after backing up the cluster and application data"
fi

WORKER_NAMES=()
WORKER_IPS=()
if [ "${WORKERS+x}" = x ]; then
    for pair in "${WORKERS[@]}"; do
        WORKER_NAMES+=("${pair%%=*}")
        WORKER_IPS+=("${pair#*=}")
    done
fi

if is_pve; then
    for ctid in "${PVE_CTIDS[@]}" ${PVE_WORKER_CTIDS[@]+"${PVE_WORKER_CTIDS[@]}"}; do
        ha-manager remove "ct:$ctid" >/dev/null 2>&1 || true
    done
fi

for name in "${NODE_NAMES[@]}" ${WORKER_NAMES[@]+"${WORKER_NAMES[@]}"}; do
    if node_exists "$name"; then
        info "deleting $name"
        node_delete "$name"
    fi
done
if ! is_pve && "$LXC" profile show k8s-cp >/dev/null 2>&1; then
    "$LXC" profile delete k8s-cp
fi
rm -f "$STATE"/k0s-*.yaml "$STATE"/k0s-controller-token "$STATE"/k0s-worker-token \
    "$STATE"/admin.conf "$STATE"/ca.crt "$STATE"/node-*.env "$STATE"/*.log
ok "cluster and worker data removed; host setup untouched. Application backups are not deleted."
