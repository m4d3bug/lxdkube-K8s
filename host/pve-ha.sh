#!/usr/bin/env bash
# lxc-k0s pve-ha -- reconcile PVE HA resources and placement rules for controllers/workers.
# Controllers spread over all prepared hosts. Workers use rack05/rack02; co-location is
# allowed only after a host failure, because those are the sole hosts that can hold both.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
is_pve || die "pve-ha requires LXC=\"pve\""
require_pve

ensure_resource() {
    local sid=$1
    if grep -q "service $sid " < <(ha-manager status 2>/dev/null); then
        ha-manager set "$sid" --state started --auto-rebalance 0 --failback 0 \
            --max_relocate 2 --max_restart 3 >/dev/null
    else
        ha-manager add "$sid" --state started --auto-rebalance 0 --failback 0 \
            --max_relocate 2 --max_restart 3 >/dev/null
    fi
}

rule_exists() { pvesh get "/cluster/ha/rules/$1" >/dev/null 2>&1; }

ensure_node_rule() {
    local rule=$1 resources=$2 nodes=$3 strict=$4 comment=$5
    if rule_exists "$rule"; then
        pvesh set "/cluster/ha/rules/$rule" --type node-affinity --resources "$resources" \
            --nodes "$nodes" --strict "$strict" --affinity positive --comment "$comment" >/dev/null
    else
        pvesh create /cluster/ha/rules --type node-affinity --rule "$rule" --resources "$resources" \
            --nodes "$nodes" --strict "$strict" --affinity positive --comment "$comment" >/dev/null
    fi
}

ensure_resource_rule() {
    local rule=$1 resources=$2 comment=$3
    if rule_exists "$rule"; then
        pvesh set "/cluster/ha/rules/$rule" --type resource-affinity --resources "$resources" \
            --affinity negative --comment "$comment" >/dev/null
    else
        pvesh create /cluster/ha/rules --type resource-affinity --rule "$rule" --resources "$resources" \
            --affinity negative --comment "$comment" >/dev/null
    fi
}

join_nodes() {
    local out='' h node
    declare -A seen=()
    for h in "$@"; do
        node=$(host_run "$h" hostname)
        [ -z "${seen[$node]+x}" ] || continue
        seen[$node]=1
        out+="${out:+,}${node}:1"
    done
    printf '%s\n' "$out"
}

for ctid in "${PVE_CTIDS[@]}"; do ensure_resource "ct:$ctid"; done
if [ "${PVE_HA_EXTRA_CTIDS+x}" = x ]; then
    # Additional critical CTs are HA-managed here only; create/destroy never own their lifecycle.
    for ctid in "${PVE_HA_EXTRA_CTIDS[@]}"; do ensure_resource "ct:$ctid"; done
fi
controller_resources="ct:${PVE_CTIDS[0]},ct:${PVE_CTIDS[1]},ct:${PVE_CTIDS[2]}"
mapfile -t prepared_hosts < <(pve_unique_hosts)
controller_nodes=$(join_nodes "${prepared_hosts[@]}")
ensure_node_rule kcp-all-nodes "$controller_resources" "$controller_nodes" 0 \
    "Controllers may recover on any prepared PVE host"
ensure_resource_rule kcp-separate "$controller_resources" \
    "Keep the three controllers on separate PVE hosts"

if [ "${PVE_WORKER_CTIDS+x}" = x ]; then
    for ctid in "${PVE_WORKER_CTIDS[@]}"; do ensure_resource "ct:$ctid"; done
    worker_resources=$(printf 'ct:%s,' "${PVE_WORKER_CTIDS[@]}")
    worker_resources=${worker_resources%,}
    worker_nodes=$(join_nodes "${PVE_WORKER_HOSTS[@]}")
    ensure_node_rule kcp-worker-nodes "$worker_resources" "$worker_nodes" 1 \
        "Workers use rack05/rack02; either host may hold both after a host failure"
    # A negative resource-affinity rule between only two workers prevents failover: the
    # surviving host must be allowed to run both after the other host is lost.
    pvesh delete /cluster/ha/rules/kwk-separate >/dev/null 2>&1 || true
fi

ha-manager status | grep -E 'service ct:|quorum|master'
ok "PVE HA resources and rules reconciled"
