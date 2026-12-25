#!/usr/bin/env bash
# lxdkube pve-init -- prepare Proxmox VE hosts: kernel modules, host sysctl, CT template,
# bridge/storage verification. Never installs Incus. Safe to re-run.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
is_pve || die "pve-init requires LXC=\"pve\""
require_pve

ensure_pve_host() {
    local h=$1 id ver cg
    id=$(host_run "$h" sh -c '. /etc/os-release && printf "%s%s" "${ID:-}" "${VERSION_ID:-}"')
    ver=$(host_run "$h" sh -c '. /etc/os-release && printf "%s" "${PRETTY_NAME:-unknown}"')
    [ "$id" = debian13 ] || die "Debian 13 PVE host required on '$h', got $ver"
    cg=$(host_run "$h" stat -fc %T /sys/fs/cgroup)
    [ "$cg" = cgroup2fs ] || die "host '$h' must boot with cgroup v2, got $cg"

    host_push_file "$h" "$ROOT/host/k8s-modules.conf" /etc/modules-load.d/90-lxdkube.conf
    host_push_file "$h" "$ROOT/host/pve-sysctl.conf" /etc/sysctl.d/90-lxdkube.conf
    host_run "$h" chmod 0644 /etc/modules-load.d/90-lxdkube.conf /etc/sysctl.d/90-lxdkube.conf
    host_run "$h" systemctl restart systemd-modules-load.service \
        || die "systemd-modules-load failed on '$h' (journalctl -u systemd-modules-load)"
    host_run "$h" sysctl -q -p /etc/sysctl.d/90-lxdkube.conf

    host_run "$h" ip link show "$BRIDGE" >/dev/null 2>&1 || die "bridge '$BRIDGE' not found on '$h'"
    host_run "$h" pvesm status --storage "$STORAGE_POOL" >/dev/null 2>&1 \
        || die "storage pool '$STORAGE_POOL' not active on '$h'"
    ok "PVE host '$h' ready ($ver)"
}

for h in $(pve_unique_hosts); do
    ensure_pve_host "$h"
done

storage=${IMAGE%%:*}
rest=${IMAGE#*:}
tmpl=${rest#vztmpl/}
if [ "$rest" != "$IMAGE" ] && [ "$tmpl" != "$rest" ]; then
    if ! grep -qx "$IMAGE" < <(pveam list "$storage" 2>/dev/null | awk 'NR>1{print $1}'); then
        info "downloading CT template $tmpl into $storage"
        pveam update >/dev/null
        pveam download "$storage" "$tmpl"
    else
        ok "CT template already present: $IMAGE"
    fi
fi

exec "$ROOT/host/preflight-host.sh"
