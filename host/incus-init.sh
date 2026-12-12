#!/usr/bin/env bash
# lxdkube incus-init -- prepare the Debian 13 host: packages, kernel modules, host sysctls,
# bridge, storage pool. Safe to re-run.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root

# shellcheck disable=SC1091  # /etc/os-release
. /etc/os-release
if [ "${ID:-}" != debian ] || [ "${VERSION_ID:-}" != 13 ]; then
    die "Debian 13 host required, got ${PRETTY_NAME:-unknown}"
fi
[ "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs ] || die "host must boot with cgroup v2 (systemd.unified_cgroup_hierarchy=1)"

export DEBIAN_FRONTEND=noninteractive
info "installing Incus"
# Acquire::Retries: downloads that break on the way are retried instead of ending the run.
APT=(-o Acquire::Retries=5)
apt-get "${APT[@]}" update -qq
apt-get "${APT[@]}" install -y -qq incus btrfs-progs curl jq openssl >/dev/null

# Host-level state: kernel modules and sysctls, installed from host/ as two drop-in files so
# that systemd re-applies them at every boot and `lxdkube preflight` can compare the installed
# copies with this checkout. A container cannot load modules, and these sysctls are global.
# Order matters once: net.netfilter.nf_conntrack_max only exists once nf_conntrack is loaded,
# and systemd runs systemd-modules-load before systemd-sysctl, both before Incus starts.
install -m 0644 "$ROOT/host/k8s-modules.conf" /etc/modules-load.d/90-lxdkube.conf
install -m 0644 "$ROOT/host/host-sysctl.conf" /etc/sysctl.d/90-lxdkube.conf
systemctl restart systemd-modules-load.service \
    || die "systemd-modules-load failed: a module in host/k8s-modules.conf is missing from $(uname -r) (journalctl -u systemd-modules-load)"
sysctl -q -p /etc/sysctl.d/90-lxdkube.conf

require_incus

if ! "$LXC" network show "$BRIDGE" >/dev/null 2>&1; then
    info "creating bridge $BRIDGE ($BRIDGE_CIDR)"
    # shellcheck disable=SC2086
    "$LXC" network create "$BRIDGE" --type bridge \
        "ipv4.address=$BRIDGE_CIDR" ipv4.nat=true "ipv4.dhcp.ranges=$BRIDGE_DHCP_RANGE" ipv6.address=none >/dev/null
fi

if ! "$LXC" storage show "$STORAGE_POOL" >/dev/null 2>&1; then
    # dir: any path on the host. btrfs: a block device, or no source at all, in which case
    # Incus creates a loop-backed volume (STORAGE_SIZE) under its own storage-pools directory.
    case "$STORAGE_DRIVER" in
        dir)
            mkdir -p "$STORAGE_SOURCE"
            "$LXC" storage create "$STORAGE_POOL" dir "source=$STORAGE_SOURCE" >/dev/null ;;
        btrfs)
            # shellcheck disable=SC2086
            "$LXC" storage create "$STORAGE_POOL" btrfs ${STORAGE_SOURCE:+"source=$STORAGE_SOURCE"} "size=$STORAGE_SIZE" >/dev/null ;;
        *) die "STORAGE_DRIVER must be dir or btrfs, got $STORAGE_DRIVER" ;;
    esac
    ok "created storage pool $STORAGE_POOL ($STORAGE_DRIVER)"
fi

ok "host ready: $("$LXC" version | awk '/Server version/{print $NF}')"
exec "$ROOT/host/preflight-host.sh"
