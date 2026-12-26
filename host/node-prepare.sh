#!/usr/bin/env bash
# lxdkube prepare -- ship node/ to every master and run the node-side preparation in parallel.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus
mkdir -p "$STATE"
chmod 0700 "$STATE"

prepare_one() { sync_kernel_config "$NAME"; push_node_tree "$NAME" "$IP"; node_exec "$NAME" node.sh prepare; }

info "preparing ${NODE_NAMES[*]} (k0s $K0S_VERSION)"
for_each_node_parallel prepare prepare_one || die "node preparation failed, see $STATE/prepare-*.log"
grep -h '^\[.. \] kcp\|^\[ok\]' "$STATE"/prepare-*.log >&2 || true
ok "controllers prepared: k0s $K0S_VERSION"
