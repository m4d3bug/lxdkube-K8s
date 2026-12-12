#!/usr/bin/env bash
# lxdkube create -- render the node profile and launch the three masters.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus
PROFILE=k8s-cp

rendered=$(mktemp)
trap 'rm -f "$rendered"' EXIT
sed -e "s|@@MASTER_CPU@@|$MASTER_CPU|g" -e "s|@@MASTER_MEMORY@@|$MASTER_MEMORY|g" \
    -e "s|@@BRIDGE@@|$BRIDGE|g" -e "s|@@STORAGE_POOL@@|$STORAGE_POOL|g" \
    "$ROOT/host/k8s-cp-profile.yaml" >"$rendered"

if "$LXC" profile show "$PROFILE" >/dev/null 2>&1; then
    "$LXC" profile edit "$PROFILE" <"$rendered" >/dev/null
else
    "$LXC" profile create "$PROFILE"
    "$LXC" profile edit "$PROFILE" <"$rendered" >/dev/null
fi
ok "profile $PROFILE applied"

for i in "${!NODE_NAMES[@]}"; do
    name=${NODE_NAMES[i]} ip=${NODE_IPS[i]}
    if "$LXC" info "$name" >/dev/null 2>&1; then
        info "$name already exists"
    else
        info "creating $name at $ip"
        # The first of the three downloads the image from the image server; a lost packet must
        # not end the run.
        retry 5 5 "$LXC" create "$IMAGE" "$name" --profile "$PROFILE" >/dev/null
        "$LXC" config device override "$name" eth0 "ipv4.address=$ip" >/dev/null
    fi
    running "$name" || "$LXC" start "$name" >/dev/null
done

for name in "${NODE_NAMES[@]}"; do
    booted() { [[ $(in_node "$name" -- systemctl is-system-running 2>/dev/null) =~ ^(running|degraded)$ ]]; }
    wait_for 180 "$name booted" booted
done

for name in "${NODE_NAMES[@]}"; do "$LXC" list --format csv -c ns4 "$name"; done | column -t -s,
