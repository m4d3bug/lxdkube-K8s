#!/usr/bin/env bash
# shellcheck shell=bash disable=SC1091
# Checks run inside a controller container by `node.sh preflight`. Requires common.sh + node.env.
# Every helper prints the reason on failure and returns non-zero.

unprivileged() {
    local outside
    outside=$(awk 'NR==1{print $2}' /proc/self/uid_map)
    [ "$outside" != 0 ] || { echo "container root is host root: security.privileged must stay false"; return 1; }
}

# Native overlayfs is what decides overlayfs vs fuse-overlayfs. The probe lives where
# containerd puts its snapshots, so it performs the exact mount the snapshotter performs.
overlay_mount_works() {
    local d=/var/lib/k0s/.overlay-probe err
    mkdir -p "$d/upper" "$d/work" "$d/mnt"
    if err=$(mount -t overlay overlay -o "lowerdir=/usr,upperdir=$d/upper,workdir=$d/work" "$d/mnt" 2>&1); then
        umount "$d/mnt"
        rm -rf "$d"
    else
        rm -rf "$d"
        echo "mount -t overlay: $err"
        return 1
    fi
}

# /proc/modules is the host's: a container cannot load anything, it can only use what is there.
# Some kernels (e.g. PVE 7.0) compile br_netfilter built-in rather than as a module.
loaded_on_host() {
    local m
    for m in "$@"; do
        if grep -qw "$m" /proc/modules || [ -d "/sys/module/$m" ]; then continue; fi
        if [ "$m" = br_netfilter ] && [ -e /proc/sys/net/bridge/bridge-nf-call-iptables ]; then continue; fi
        echo "$m is not loaded on the host (host/k8s-modules.conf)"
        return 1
    done
}

cgroup_controllers() {
    local have c
    have=" $(tr ' ' '\n' </sys/fs/cgroup/cgroup.controllers | sort | tr '\n' ' ')"
    for c in cpu cpuset io memory pids; do
        [[ $have == *" $c "* ]] || { echo "missing controller: $c (have:$have)"; return 1; }
    done
}

subgroup_can_be_created() {
    mkdir /sys/fs/cgroup/.lxdkube-probe 2>/dev/null || { echo "cannot create a cgroup under /sys/fs/cgroup"; return 1; }
    rmdir /sys/fs/cgroup/.lxdkube-probe
}

no_swap_for_kubelet() {
    [ "$(wc -l </proc/swaps)" -le 1 ] || { cat /proc/swaps; return 1; }
    if [ -e /sys/fs/cgroup/memory.swap.max ] && [ "$(cat /sys/fs/cgroup/memory.swap.max)" = 0 ]; then
        return 0
    fi
    # PVE lxc-pve enforces swap:0 on the outer container cgroup and exposes SwapTotal: 0 kB via lxcfs.
    [ "$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)" = 0 ]
}

# systemd_seconds DURATION -> whole seconds of a duration as systemd writes it ("20s", "1min 30s").
systemd_seconds() { systemd-analyze timespan "$1" 2>/dev/null | awk '$1 == "μs:" { printf "%d", $2 / 1000000 }'; }

# systemd_stop_timeout -> the stop timeout PID 1 runs with is MASTER_STOP_TIMEOUT, installed by
# `lxdkube prepare`. It bounds how long `pct stop` waits before it kills what does not stop.
systemd_stop_timeout() {
    local have
    have=$(systemctl show -p DefaultTimeoutStopUSec --value)
    [ "$(systemd_seconds "$MASTER_STOP_TIMEOUT")" = "$(systemd_seconds "$have")" ] \
        || { echo "systemd's stop timeout is ${have:-unknown}, not $MASTER_STOP_TIMEOUT: run 'lxdkube prepare'"; return 1; }
}

ge() { [ "$1" -ge "$2" ] || { echo "got $1, need >= $2"; return 1; }; }

df_free_gib() { df -BG --output=avail "$1" | awk 'NR==2{gsub(/G/,""); print $1}'; }

mem_mib() { awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo; }

k0s_binary_is_pinned() {
    [ -x /usr/local/bin/k0s ] || { echo "/usr/local/bin/k0s missing: run 'lxdkube prepare'"; return 1; }
    local got
    got=$(sha256sum /usr/local/bin/k0s | awk '{print $1}')
    [ "$got" = "$K0S_SHA256" ] || { echo "k0s binary: got $got, want $K0S_SHA256"; return 1; }
}

flush_probe_chain() {  # flush_probe_chain FAMILY
    local t
    for t in filter nat mangle raw; do "$1" -t "$t" -F LXDKUBE_PREFLIGHT 2>/dev/null; "$1" -t "$t" -X LXDKUBE_PREFLIGHT 2>/dev/null; done
}

iptables_backend() {  # iptables_backend BINARY -> prints nft or legacy
    local link
    link=$(readlink -f "$(command -v "$1")")
    case ${link##*/} in
        xtables-nft-multi) echo nft ;;
        xtables-legacy-multi) echo legacy ;;
        *) echo unknown ;;
    esac
}

uses_nft_backend() {
    local b got
    for b in iptables ip6tables; do
        got=$(iptables_backend "$b")
        [ "$got" = nft ] || { echo "$b is $got, not the nf_tables backend (xtables-nft-multi)"; return 1; }
    done
}

# One rule per kernel match/target that kube-proxy (iptables mode) and Calico program.
#                 comment  mark  tcp   statistic       conntrack  multiport  addrtype            set         mark
#             MASQUERADE / REDIRECT / DNAT / REJECT
iptables_roundtrip() {
    local fam t set family ok rules r
    for fam in iptables ip6tables; do
        if [ "$fam" = iptables ]; then
            set=lxdkube-preflight family=inet
            rules=("-t nat -A LXDKUBE_PREFLIGHT -p tcp -m comment --comment lxdkube -j DNAT --to-destination $NODE_IP:6443")
        else
            set=lxdkube-preflight6 family=inet6
            rules=()
        fi
        ipset create "$set" hash:ip family "$family" || { echo "ipset: no IP set support"; return 1; }
        for t in filter nat mangle raw; do
            $fam -t "$t" -N LXDKUBE_PREFLIGHT 2>&1 || { flush_probe_chain "$fam"; ipset destroy "$set"; return 1; }
        done
        ok=1
        $fam -t nat -A LXDKUBE_PREFLIGHT -m comment --comment lxdkube -m mark --mark 0x2000 -j MASQUERADE 2>&1 || ok=0
        $fam -t nat -A LXDKUBE_PREFLIGHT -p tcp -m statistic --mode random --probability 0.5 -j REDIRECT --to-ports 6443 2>&1 || ok=0
        for r in "${rules[@]}"; do
            # shellcheck disable=SC2086  # each entry is one rule, split into words
            $fam $r 2>&1 || ok=0
        done
        $fam -t filter -A LXDKUBE_PREFLIGHT -p tcp -m conntrack --ctstate NEW -m multiport --dports 80,443 -m addrtype --dst-type LOCAL -j REJECT 2>&1 || ok=0
        $fam -t raw -A LXDKUBE_PREFLIGHT -m set --match-set "$set" src -j MARK --set-xmark 0x1/0x1 2>&1 || ok=0
        flush_probe_chain "$fam"
        ipset destroy "$set"
        [ "$ok" = 1 ] || { echo "$fam: a rule used by kube-proxy/Calico was rejected (kernel module missing on the host)"; return 1; }
    done
}

# conntrack only attaches to a network namespace once a rule needs it, so install one first.
conntrack_works() {
    local gw found
    gw=$(ip -4 route | awk '/^default/{print $3; exit}')
    iptables -t filter -I OUTPUT -m conntrack --ctstate NEW -j ACCEPT
    echo x >/dev/udp/"$gw"/16666
    sleep 0.3
    found=$(conntrack -L -p udp --dport 16666 2>/dev/null | grep -c udp)
    conntrack -D -p udp --dport 16666 >/dev/null 2>&1 || true
    iptables -t filter -D OUTPUT -m conntrack --ctstate NEW -j ACCEPT
    [ "$found" -ge 1 ] || { echo "an outbound UDP flow did not show up in the conntrack table"; return 1; }
}

reachable() {  # reachable URL
    local code
    code=$(curl -sS -o /dev/null -m 20 -w '%{http_code}' "$1" 2>&1) || { echo "$1: $code"; return 1; }
    case "$code" in 200 | 401 | 403) ;; *) echo "$1: HTTP $code"; return 1 ;; esac
}

# The check from kubernetes.io "Operating etcd clusters for Kubernetes": 22 MiB of
# sequential 2300-byte writes, each one fsync'd. Prints the 99th percentile in ms.
etcd_fsync_p99_ms() {
    local dir=/var/lib/k0s/etcd p99
    mkdir -p "$dir"
    p99=$(fio --rw=write --ioengine=sync --fdatasync=1 --directory="$dir" --size=22m --bs=2300 \
        --name=etcd-fsync-check --output-format=json 2>/dev/null | jq -r '.jobs[0].sync.lat_ns.percentile."99.000000" / 1000000')
    rm -f "$dir"/etcd-fsync-check.*
    echo "${p99:-NaN}"
}

# k0s sysinfo: the distribution's own pre-flight checks. Needs the k0s binary from
# `lxdkube prepare`. One finding is expected and tolerated in an unprivileged container:
# k0s detects the cgroup v2 "devices" controller by attaching an eBPF device filter, which
# a container without CAP_BPF/CAP_SYS_ADMIN cannot do (EPERM, MEMLOCK cannot be raised).
# k0s install controller is run with --ignore-pre-flight-checks for exactly this reason.
# Every other error category is a real failure.
k0s_sysinfo() {
    [ -x /usr/local/bin/k0s ] || { echo "/usr/local/bin/k0s missing: run 'lxdkube prepare'"; return 1; }
    local out err
    # k0s sysinfo exits non-zero whenever any finding is not a pass; the JSON report is still
    # complete, so the exit status is ignored and the categories are judged here.
    out=$(k0s sysinfo -o json 2>/dev/null) || true
    [ -n "$out" ] || { echo "k0s sysinfo produced no JSON report"; return 1; }
    err=$(jq -r --arg ok os.cgroups.devices '
        [.[] | select(.category == "error")
         | select((.path | join(".")) != $ok)
         | "\(.path | join(".")): \(.prop) \(.message)"] | join("; ")' <<<"$out" 2>/dev/null) \
        || { echo "k0s sysinfo report is not valid JSON"; return 1; }
    [ -z "$err" ] || { echo "$err"; return 1; }
    jq -r '.[] | select(.category == "error") | "  tolerated: \( .path | join(".") ) (eBPF probe in an unprivileged container)"' <<<"$out" \
        | while read -r l; do warn "$l"; done
    return 0
}

preflight_report() {
    local readable=no p99 max_fsync
    check_init
    printf '%s: %s, kernel %s, %s CPU, %s MiB RAM\n' "$NODE_NAME" "$(. /etc/os-release && echo "$PRETTY_NAME")" \
        "$(uname -r)" "$(nproc)" "$(mem_mib)"

    info "LXC/kernel boundary"
    check "unprivileged container (root maps to an unprivileged host UID)" -- unprivileged
    check "/dev/kmsg present (profile device: survives restarts and host reboots)" -- test -c /dev/kmsg
    if [ -n "$(timeout 1 cat /dev/kmsg 2>/dev/null | head -c 1)" ]; then readable=yes; fi
    info "  /dev/kmsg readable: $readable  (host kernel.dmesg_restrict=$(cat /proc/sys/kernel/dmesg_restrict); kubelet >= 1.37 starts without its OOM watcher when 'no')"
    check "nf_tables, overlay, br_netfilter, nf_conntrack are loaded on the host" -- loaded_on_host nf_tables overlay br_netfilter nf_conntrack
    check "native overlayfs mounts (fuse-overlayfs is not needed)" -- overlay_mount_works
    check "/proc/sys/net is writable (namespaced sysctls)" -- sysctl -q -w "net.ipv4.conf.all.rp_filter=$(cat /proc/sys/net/ipv4/conf/all/rp_filter)"

    info "cgroup v2"
    check "unified hierarchy" -- test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
    check "cpu, cpuset, io, memory, pids controllers delegated to the container" -- cgroup_controllers
    check "sub-cgroups can be created under the container root" -- subgroup_can_be_created
    check "no swap for the kubelet (/proc/swaps empty, memory.swap.max = 0)" -- no_swap_for_kubelet
    check "systemd stops a unit after $MASTER_STOP_TIMEOUT at most (so a controller stops within it)" -- systemd_stop_timeout

    info "k0s runtime"
    check "k0s binary is present and matches the pinned checksum" -- k0s_binary_is_pinned
    check "k0s version is $K0S_VERSION" -- sh -c 'test "$(k0s version | head -c 7)" = "'"${K0S_VERSION%%+*}"'" || k0s version | grep -q "$K0S_VERSION"'
    check "k0s controller preflight (k0s sysinfo) passes" -- k0s_sysinfo

    info "network stack"
    check "net.ipv4.ip_forward = 1" -- test "$(cat /proc/sys/net/ipv4/ip_forward)" = 1
    check "net.bridge.bridge-nf-call-iptables = 1" -- test "$(cat /proc/sys/net/bridge/bridge-nf-call-iptables)" = 1
    info "  iptables -> $(readlink -f "$(command -v iptables)"), ip6tables -> $(readlink -f "$(command -v ip6tables)")"
    check "iptables and ip6tables resolve to xtables-nft-multi (the backend host/k8s-modules.conf is for)" -- uses_nft_backend
    check "IPv4+IPv6 filter/nat/mangle/raw rules with the matches kube-proxy and Calico use" -- iptables_roundtrip
    check "conntrack tracks a flow and is readable over netlink" -- conntrack_works
    check "quay.io reachable (k0s system images)" -- reachable https://quay.io/v2/
    check "ghcr.io reachable (system images)" -- reachable https://ghcr.io/v2/
    check "docker.io reachable (Calico images)" -- reachable https://registry-1.docker.io/v2/

    info "node capacity and storage"
    check ">= 2 CPUs" -- ge "$(nproc)" 2
    check ">= 1700 MiB RAM ($(mem_mib) MiB)" -- ge "$(mem_mib)" 1700
    check ">= 10 GiB free under /var/lib" -- ge "$(df_free_gib /var/lib)" 10
    p99=$(etcd_fsync_p99_ms)
    max_fsync=${ETCD_FSYNC_MAX_MS:-10}
    if [ "$max_fsync" -eq 0 ]; then
        info "  etcd fsync on /var/lib/k0s/etcd: 99th percentile ${p99} ms (ETCD_FSYNC_MAX_MS=0, warn-only)"
    else
        check "etcd fsync on /var/lib/k0s/etcd: 99th percentile ${p99} ms (threshold ${max_fsync} ms; etcd logs 'slow fsync' above 10 ms)" \
            -- awk -v v="$p99" -v m="$max_fsync" 'BEGIN { exit !(v < m) }'
    fi
    check "/lib/modules exists (calico-node bind-mounts it; runc needs the source)" -- test -d /lib/modules
    check "/etc/cni/net.d and /opt/cni/bin exist (calico-node DirectoryOrCreate hostPaths)" \
        -- test -d /etc/cni/net.d && test -d /opt/cni/bin

    check_done
}
