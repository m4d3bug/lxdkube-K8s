#!/usr/bin/env bash
# lxdkube create -- render the node profile and launch the three masters.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus

create_incus() {
    local PROFILE=k8s-cp rendered i name ip
    rendered=$(mktemp)
    trap 'rm -f "$rendered"' RETURN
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
        if node_exists "$name"; then
            info "$name already exists"
        else
            info "creating $name at $ip"
            retry 5 5 "$LXC" create "$IMAGE" "$name" --profile "$PROFILE" >/dev/null
            "$LXC" config device override "$name" eth0 "ipv4.address=$ip" >/dev/null
        fi
        running "$name" || node_start "$name"
    done
}

create_pve() {
    local i name ip host ctid mem_mib cidr_bits conf
    mem_mib=$(memory_mib "$MASTER_MEMORY")
    cidr_bits=${BRIDGE_CIDR#*/}
    for i in "${!NODE_NAMES[@]}"; do
        name=${NODE_NAMES[i]} ip=${NODE_IPS[i]}
        host=${PVE_HOSTS[i]} ctid=${PVE_CTIDS[i]}
        conf="/etc/pve/lxc/${ctid}.conf"
        if node_exists "$name"; then
            info "$name (CT $ctid on $host) already exists"
        else
            info "creating $name (CT $ctid on $host) at $ip"
            host_run "$host" pct create "$ctid" "$IMAGE" \
                --hostname "$name" --cores "$MASTER_CPU" --memory "$mem_mib" --swap 0 \
                --rootfs "${STORAGE_POOL}:${PVE_DISK_SIZE}" \
                --unprivileged "$PVE_UNPRIVILEGED" \
                --features "nesting=1,keyctl=1" --onboot 1 \
                --nameserver "$PVE_NAMESERVER" \
                --net0 "name=${NODE_INTERFACE},bridge=${BRIDGE},gw=${PVE_GATEWAY},ip=${ip}/${cidr_bits},type=veth" >/dev/null
            host_run "$host" sh -c "
                grep -qxF 'lxc.cgroup2.devices.allow: c 1:11 rwm' '$conf' || printf '%s\n' 'lxc.cgroup2.devices.allow: c 1:11 rwm' >> '$conf'
                grep -qxF 'lxc.mount.entry: /dev/kmsg dev/kmsg none bind,optional,create=file' '$conf' || printf '%s\n' 'lxc.mount.entry: /dev/kmsg dev/kmsg none bind,optional,create=file' >> '$conf'
            "
        fi
        running "$name" || node_start "$name"
    done
}

if is_pve; then create_pve; else create_incus; fi

for name in "${NODE_NAMES[@]}"; do
    booted() { [[ $(in_node "$name" -- systemctl is-system-running 2>/dev/null) =~ ^(running|degraded)$ ]]; }
    wait_for 180 "$name booted" booted
done

if is_pve; then
    for name in "${NODE_NAMES[@]}"; do sync_kernel_config "$name"; done
fi

if is_pve; then
    for i in "${!NODE_NAMES[@]}"; do
        printf '%s\tCT:%s\t%s\t%s\t%s\n' "${NODE_NAMES[i]}" "${PVE_CTIDS[i]}" "${PVE_HOSTS[i]}" \
            "$(running "${NODE_NAMES[i]}" && echo RUNNING || echo STOPPED)" "${NODE_IPS[i]}"
    done | column -t
else
    for name in "${NODE_NAMES[@]}"; do "$LXC" list --format csv -c ns4 "$name"; done | column -t -s,
fi
