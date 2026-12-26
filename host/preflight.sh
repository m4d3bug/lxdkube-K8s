#!/usr/bin/env bash
# lxdkube preflight -- the host half first, then the node half on all three masters.
# Exit status is non-zero if any check fails anywhere: bootstrap refuses to run otherwise.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus
mkdir -p "$STATE"
chmod 0700 "$STATE"

info "host checks"
"$ROOT/host/preflight-host.sh"

info "node checks"
preflight_one() {
    # The checks assume a node that kubeadm has not touched yet.
    if running "$NAME" && in_node "$NAME" -- test -f /etc/kubernetes/admin.conf; then
        echo "$NAME is already a control-plane node, skipping"
        return 0
    fi
    sync_kernel_config "$NAME"
    push_node_tree "$NAME" "$IP"
    node_exec "$NAME" node.sh preflight
}
for_each_node_parallel preflight preflight_one || failed=1
for name in "${NODE_NAMES[@]}"; do sed 's/^/  /' "$STATE/preflight-$name.log"; done
[ "${failed:-0}" -eq 0 ] || die "preflight failed, full logs in $STATE/preflight-*.log"
ok "preflight passed on the host and on ${#NODE_NAMES[@]} masters"
