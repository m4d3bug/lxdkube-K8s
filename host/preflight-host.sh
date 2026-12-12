#!/usr/bin/env bash
# Host half of `lxdkube preflight`: verifies the Debian 13 host before any master
# is created or started. Exit status is non-zero if any check fails.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root

# shellcheck disable=SC1091  # /etc/os-release
. /etc/os-release
printf 'host: %s, kernel %s, %s\n' "${PRETTY_NAME:-unknown}" "$(uname -r)" \
    "$("$LXC" version 2>/dev/null | awk '/Server version/{print $NF}' || echo 'incus not reachable')"

# The module list lives in exactly one place: host/k8s-modules.conf (read into HOST_MODULES).
[ -n "$HOST_MODULES" ] || die "could not read host/k8s-modules.conf"

# ipv4_to_int ADDR -> unsigned 32-bit integer
ipv4_to_int() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    echo $(((a << 24) | (b << 16) | (c << 8) | d))
}

no_missing_modules() {
    local m missing=()
    for m in $HOST_MODULES; do
        modprobe -b "$m" 2>/dev/null || missing+=("$m")
    done
    [ ${#missing[@]} -eq 0 ] || { echo "not in $(uname -r): ${missing[*]}"; return 1; }
}

kernel_config_usable() {
    # kubeadm's SystemVerification reads /boot/config-$(uname -r). The profile exposes
    # the host's /boot read-only, so the file only has to exist on the host.
    if [ -r "/boot/config-$(uname -r)" ]; then return 0; fi
    case ",${IGNORE_PREFLIGHT_ERRORS}," in
        *,SystemVerification,*) warn "no kernel config in /boot: relying on IGNORE_PREFLIGHT_ERRORS"; return 0 ;;
    esac
    echo "no /boot/config-$(uname -r); set IGNORE_PREFLIGHT_ERRORS=SystemVerification in cluster.env"
    return 1
}

vip_is_free() {
    running "$FIRST" && return 0 # cluster already owns it
    ! ping -c1 -W1 "$VIP" >/dev/null 2>&1 || { echo "$VIP answers ping; another host owns it"; return 1; }
}

address_plan_is_sane() {
    local range=${BRIDGE_DHCP_RANGE%-*} end=${BRIDGE_DHCP_RANGE#*-} ip lo hi bad=()
    lo=$(ipv4_to_int "$range"); hi=$(ipv4_to_int "$end")
    for ip in "$VIP" "${NODE_IPS[@]}"; do
        if [ "$ip" = "${BRIDGE_CIDR%/*}" ]; then
            bad+=("$ip(bridge address)")
        elif [ "$(ipv4_to_int "$ip")" -ge "$lo" ] && [ "$(ipv4_to_int "$ip")" -le "$hi" ]; then
            bad+=("$ip")
        fi
    done
    [ ${#bad[@]} -eq 0 ] || { echo "inside DHCP range $BRIDGE_DHCP_RANGE or equal to the bridge: ${bad[*]}"; return 1; }
}

ge() { [ "$1" -ge "$2" ] || { echo "got $1, need >= $2"; return 1; }; }

# kubeadm issues certificates with the host clock, so the clock has to be right to the minute.
# The reference is the Date header of an HTTPS answer: it does not matter how the host keeps
# time (timesyncd, chrony, the hypervisor), and timedatectl's NTPSynchronized flag flaps on a
# network where NTP replies get lost.
clock_is_right() {
    local header remote
    header=$(curl -sI --max-time 10 https://deb.debian.org/ 2>/dev/null | awk 'tolower($1) == "date:" {print substr($0, index($0, $2))}')
    [ -n "$header" ] || { echo "https://deb.debian.org/ gave no Date header to compare with"; return 1; }
    remote=$(date -u -d "$header" +%s) || return 1
    awk -v d="$(( $(date -u +%s) - remote ))" 'BEGIN { if (d < 0) d = -d; exit !(d <= 60) }' \
        || { echo "host clock is $(( $(date -u +%s) - remote )) s off https://deb.debian.org/"; return 1; }
}

installed_copy_matches() {  # installed_copy_matches REPO_FILE INSTALLED_FILE
    [ -f "$2" ] || { echo "$2 is not installed: run 'lxdkube incus-init'"; return 1; }
    cmp -s "$1" "$2" || { echo "$2 differs from $1: run 'lxdkube incus-init'"; return 1; }
}

host_capacity() {
    local cpus mem_mib need_cpus need_mib
    cpus=$(getconf _NPROCESSORS_ONLN)
    mem_mib=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
    need_cpus=$((3 * MASTER_CPU))
    need_mib=$((3 * 2048 + 1024)) # kubeadm minimum per control plane, plus the host
    ge "$cpus" "$need_cpus" || return 1
    ge "$mem_mib" "$need_mib" || { echo "MiB RAM: got $mem_mib, need >= $need_mib"; return 1; }
}

pool_free_ge() {
    local gib=$1 avail path="$STORAGE_SOURCE"
    [ -d "$path" ] || path="/var/lib/incus/storage-pools/$STORAGE_POOL"
    avail=$(df -BG --output=avail "$path" | awk 'NR==2{gsub(/G/,""); print $1}')
    ge "$avail" "$gib" || { echo "GiB free in $STORAGE_POOL: got $avail, need >= $gib"; return 1; }
}

check_init
check "Debian 13 host" -- test "${ID:-}${VERSION_ID:-}" = debian13
check "cgroup v2 (unified hierarchy)" -- test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
check "kernel config for kubeadm SystemVerification" -- kernel_config_usable
check "kernel modules exist on host ($(wc -w <<<"$HOST_MODULES") names from host/k8s-modules.conf)" -- no_missing_modules
check "they are loaded at every boot (/etc/modules-load.d/90-lxdkube.conf matches)" -- installed_copy_matches "$ROOT/host/k8s-modules.conf" /etc/modules-load.d/90-lxdkube.conf
check "host sysctls persist across reboots (/etc/sysctl.d/90-lxdkube.conf matches)" -- installed_copy_matches "$ROOT/host/host-sysctl.conf" /etc/sysctl.d/90-lxdkube.conf
check "fs.inotify.max_user_instances >= 8192" -- ge "$(sysctl -n fs.inotify.max_user_instances)" 8192
check "fs.inotify.max_user_watches >= 524288" -- ge "$(sysctl -n fs.inotify.max_user_watches)" 524288
# One limit for every network namespace, and the masters cannot change it: kube-proxy's floor
# is 131072 per node.
check "net.netfilter.nf_conntrack_max >= 131072 ($(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo unset))" \
    -- ge "$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)" 131072
info "  time synchronisation service: $(timedatectl show -p NTP --value 2>/dev/null || echo unknown) (NTP), timedatectl says synchronized: $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
check "host clock is within 60 s of https://deb.debian.org/ (kubeadm issues certificates with it)" -- clock_is_right
check "container manager daemon reachable" -- "$LXC" storage list
check "bridge $BRIDGE exists" -- "$LXC" network show "$BRIDGE"
check "  address is $BRIDGE_CIDR" -- test "$("$LXC" network get "$BRIDGE" ipv4.address)" = "$BRIDGE_CIDR"
check "VIP and master IPs avoid the DHCP range and the bridge" -- address_plan_is_sane
check "VIP $VIP is free" -- vip_is_free
check "storage pool $STORAGE_POOL exists" -- "$LXC" storage show "$STORAGE_POOL"
check "  >= 30 GiB free" -- pool_free_ge 30
check "host has >= $((3 * MASTER_CPU)) CPUs and >= $((3 * 2048 + 1024)) MiB RAM" -- host_capacity
check_done
