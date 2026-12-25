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
if is_pve; then
    printf 'host: %s, kernel %s, %s\n' "${PRETTY_NAME:-unknown}" "$(uname -r)" \
        "$(pveversion 2>/dev/null || echo 'pve not reachable')"
else
    printf 'host: %s, kernel %s, %s\n' "${PRETTY_NAME:-unknown}" "$(uname -r)" \
        "$("$LXC" version 2>/dev/null | awk '/Server version/{print $NF}' || echo 'incus not reachable')"
fi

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

pve_host_os_is_deb13() {
    [ "$(host_run "$1" sh -c '. /etc/os-release && printf "%s%s" "${ID:-}" "${VERSION_ID:-}"')" = debian13 ]
}

pve_no_missing_modules() {
    local h=$1 m missing=()
    for m in $HOST_MODULES; do
        host_run "$h" modprobe -b "$m" >/dev/null 2>&1 || missing+=("$m")
    done
    [ ${#missing[@]} -eq 0 ] || { echo "missing on $h: ${missing[*]}"; return 1; }
}

pve_installed_copy_matches() {
    local h=$1 src=$2 dst=$3 want got
    want=$(sha256sum "$src" | awk '{print $1}')
    got=$(host_run "$h" sha256sum "$dst" 2>/dev/null | awk '{print $1}' || true)
    [ -n "$got" ] || { echo "$dst missing on $h: run 'lxdkube pve-init'"; return 1; }
    [ "$want" = "$got" ] || { echo "$dst differs from $src on $h: run 'lxdkube pve-init'"; return 1; }
}

pve_bridge_in_subnet() {
    local h=$1 cidr ip
    cidr=$(host_run "$h" ip -4 -o addr show dev "$BRIDGE" 2>/dev/null | awk 'NR==1{print $4}')
    [ -n "$cidr" ] || { echo "bridge $BRIDGE has no IPv4 on $h"; return 1; }
    ip=${cidr%/*}
    in_bridge_subnet "$ip" || { echo "$BRIDGE IP $cidr on $h is outside $BRIDGE_CIDR"; return 1; }
}

pve_pool_free_ge() {
    local h=$1 gib=$2 avail
    avail=$(host_run "$h" pvesm status --storage "$STORAGE_POOL" 2>/dev/null | awk 'NR==2 && $3=="active" {printf "%d", $6/1048576}')
    [ -n "$avail" ] || { echo "storage $STORAGE_POOL not active on $h"; return 1; }
    ge "$avail" "$gib" || { echo "GiB free in $STORAGE_POOL on $h: got $avail, need >= $gib"; return 1; }
}

pve_host_capacity() {
    local h=$1 cnt=0 entry cpus mem_mib need_cpus need_mib
    for entry in "${PVE_HOSTS[@]}"; do
        [ "$entry" != "$h" ] || cnt=$((cnt + 1))
    done
    cpus=$(host_run "$h" getconf _NPROCESSORS_ONLN)
    # shellcheck disable=SC2016  # $2 is awk's field inside single quotes
    mem_mib=$(host_run "$h" awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
    need_cpus=$((cnt * MASTER_CPU))
    need_mib=$((cnt * 2048 + 1024))
    ge "$cpus" "$need_cpus" || return 1
    ge "$mem_mib" "$need_mib" || { echo "MiB RAM on $h: got $mem_mib, need >= $need_mib"; return 1; }
}

pve_kernel_config_usable() {
    local h=$1 krel
    krel=$(host_run "$h" uname -r)
    if host_run "$h" test -r "/boot/config-$krel"; then return 0; fi
    case ",${IGNORE_PREFLIGHT_ERRORS}," in
        *,SystemVerification,*) warn "no kernel config in /boot on $h: relying on IGNORE_PREFLIGHT_ERRORS"; return 0 ;;
    esac
    echo "no /boot/config-$krel on $h"
    return 1
}

check_init
if is_pve; then
    for h in $(pve_unique_hosts); do
        info "PVE host: $h"
        check "[$h] Debian 13 host" -- pve_host_os_is_deb13 "$h"
        check "[$h] cgroup v2 (unified hierarchy)" -- test "$(host_run "$h" stat -fc %T /sys/fs/cgroup)" = cgroup2fs
        check "[$h] kernel config for kubeadm SystemVerification" -- pve_kernel_config_usable "$h"
        check "[$h] kernel modules exist ($(wc -w <<<"$HOST_MODULES") names from host/k8s-modules.conf)" -- pve_no_missing_modules "$h"
        check "[$h] modules persist at boot (/etc/modules-load.d/90-lxdkube.conf matches)" \
            -- pve_installed_copy_matches "$h" "$ROOT/host/k8s-modules.conf" /etc/modules-load.d/90-lxdkube.conf
        check "[$h] host sysctl persists at boot (/etc/sysctl.d/90-lxdkube.conf matches)" \
            -- pve_installed_copy_matches "$h" "$ROOT/host/pve-sysctl.conf" /etc/sysctl.d/90-lxdkube.conf
        check "[$h] fs.inotify.max_user_instances >= 8192" -- ge "$(host_run "$h" sysctl -n fs.inotify.max_user_instances)" 8192
        check "[$h] fs.inotify.max_user_watches >= 524288" -- ge "$(host_run "$h" sysctl -n fs.inotify.max_user_watches)" 524288
        check "[$h] net.netfilter.nf_conntrack_max >= 131072" \
            -- ge "$(host_run "$h" sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)" 131072
        check "[$h] pct and pvesm reachable" -- host_run "$h" sh -c 'command -v pct >/dev/null && pvesm status >/dev/null'
        check "[$h] bridge $BRIDGE exists in subnet $BRIDGE_CIDR" -- pve_bridge_in_subnet "$h"
        check "[$h] storage pool $STORAGE_POOL active with >= 30 GiB free" -- pve_pool_free_ge "$h" 30
        check "[$h] capacity sufficient for assigned masters" -- pve_host_capacity "$h"
    done
    check "host clock is within 60 s of https://deb.debian.org/" -- clock_is_right
    check "VIP and master IPs avoid the DHCP range and the bridge" -- address_plan_is_sane
    check "VIP $VIP is free" -- vip_is_free
else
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
fi
check_done
