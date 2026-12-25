#!/usr/bin/env bash
# shellcheck shell=bash disable=SC1091
# Checks run inside a master container by `node.sh preflight`. Requires common.sh + node.env.
# Every helper prints the reason on failure and returns non-zero.

unprivileged() {
    local outside
    outside=$(awk 'NR==1{print $2}' /proc/self/uid_map)
    [ "$outside" != 0 ] || { echo "container root is host root: security.privileged must stay false"; return 1; }
}

# Native overlayfs is what decides overlayfs vs fuse-overlayfs. The probe lives where
# containerd puts its snapshots, so it performs the exact mount the snapshotter performs.
overlay_mount_works() {
    local d=/var/lib/containerd/.overlay-probe err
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
# `lxdkube prepare`. It bounds how long `incus stop` waits before it kills what does not stop.
systemd_stop_timeout() {
    local have
    have=$(systemctl show -p DefaultTimeoutStopUSec --value)
    [ "$(systemd_seconds "$MASTER_STOP_TIMEOUT")" = "$(systemd_seconds "$have")" ] \
        || { echo "systemd's stop timeout is ${have:-unknown}, not $MASTER_STOP_TIMEOUT: run 'lxdkube prepare'"; return 1; }
}

ge() { [ "$1" -ge "$2" ] || { echo "got $1, need >= $2"; return 1; }; }

df_free_gib() { df -BG --output=avail "$1" | awk 'NR==2{gsub(/G/,""); print $1}'; }

mem_mib() { awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo; }

held() {
    local p
    for p in containerd.io kubelet kubeadm kubectl; do
        apt-mark showhold | grep -qx "$p" || { echo "$p is not held (apt-mark hold)"; return 1; }
    done
}

versions_match() {
    local want="v$K8S_VERSION" got
    for b in kubelet kubeadm kubectl; do
        case $b in
            kubelet) got=$(kubelet --version | grep -E -o 'v[0-9]+\.[0-9]+\.[0-9]+') ;;
            kubeadm) got=$(kubeadm version -o short) ;;
            kubectl) got=$(kubectl version --client 2>/dev/null | awk '/Client Version:/{print $3}') ;;
        esac
        [ "$got" = "$want" ] || { echo "$b: got ${got:-unknown}, want $want"; return 1; }
    done
}

cri_snapshotter() {
    local snap
    snap=$(containerd config dump 2>/dev/null | sed -n "/^  \[plugins.'io.containerd.cri.v1.images'\]/{n;s/^ *//;p}")
    [ "$snap" = "snapshotter = 'overlayfs'" ] || { echo "CRI images plugin: ${snap:-snapshotter line not found in containerd config dump}"; return 1; }
}

runc_options() { crictl info 2>/dev/null | jq -r '.config.containerd.runtimes.runc.options.SystemdCgroup // "unreported"'; }

# The preflight sandbox is configured through a temporary CNI conflist. The kubelet runs
# whatever it finds first in /etc/cni/net.d, so one left behind would give the real pods of a
# later bootstrap link-local addresses. It is removed before the probe and on every exit path.
sandbox_cleanup() {
    rm -f /etc/cni/net.d/99-lxdkube-preflight.conflist /etc/lxdkube/preflight-sandbox.json
    rm -rf /var/lib/cni/networks/lxdkube-preflight /tmp/lxdkube-preflight
}

# The decisive runtime check: create a real pod sandbox. It exercises the whole chain
# runc, oom_score_adj, AppArmor, overlayfs rootfs, cgroup scope and network namespace, and
# fails with the kernel's own words if the container is missing a right.
sandbox_roundtrip() {
    local conflist=/etc/cni/net.d/99-lxdkube-preflight.conflist cfg=/etc/lxdkube/preflight-sandbox.json out stale
    trap sandbox_cleanup RETURN
    sandbox_cleanup
    # A sandbox left behind by an interrupted earlier run would reserve the name.
    for stale in $(crictl pods -q --name lxdkube-preflight); do crictl rmp -f "$stale" >/dev/null 2>&1 || true; done
    install -d /etc/cni/net.d /etc/lxdkube
    # loopback + a point-to-point veth with a link-local address: no bridge or other
    # residue is left in the node's network namespace once the sandbox is gone.
    printf '%s\n' '{"cniVersion":"1.0.0","name":"lxdkube-preflight","plugins":[{"type":"loopback"},{"type":"ptp","ipam":{"type":"host-local","subnet":"169.254.254.0/24"}}]}' >"$conflist"
    printf '%s\n' '{"metadata":{"name":"lxdkube-preflight","namespace":"default","uid":"lxdkube-preflight"},"log_directory":"/tmp/lxdkube-preflight","linux":{"cgroup_parent":"lxdkube-preflight.slice"}}' >"$cfg"
    if ! out=$(crictl runp "$cfg" 2>&1); then
        # shellcheck disable=SC2001  # drop the timestamp prefix of containerd log lines
        printf '%s\n' "$out" | sed 's/^time=[^ ]* //' | tail -n 3
        return 1
    fi
    crictl stopp "$out" >/dev/null 2>&1 || true
    crictl rmp -f "$out" >/dev/null 2>&1 || true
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
    local dir=/var/lib/etcd p99
    mkdir -p "$dir"
    p99=$(fio --rw=write --ioengine=sync --fdatasync=1 --directory="$dir" --size=22m --bs=2300 \
        --name=etcd-fsync-check --output-format=json 2>/dev/null | jq -r '.jobs[0].sync.lat_ns.percentile."99.000000" / 1000000')
    rm -f "$dir"/etcd-fsync-check.*
    echo "${p99:-NaN}"
}

# kubeadm's own preflight, with the same overrides the real init will carry.
kubeadm_preflight() {
    local cfg=/etc/lxdkube/kubeadm-preflight.yaml out
    cat >"$cfg" <<EOF
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: $NODE_IP
  bindPort: 6443
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
  ignorePreflightErrors: $(yaml_string_list "$IGNORE_PREFLIGHT_ERRORS")
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: $K8S_VERSION
controlPlaneEndpoint: $VIP:6443
networking:
  podSubnet: $POD_CIDR
  serviceSubnet: $SERVICE_CIDR
  dnsDomain: $DNS_DOMAIN
EOF
    if ! out=$(kubeadm init phase preflight --config "$cfg" 2>&1); then
        # shellcheck disable=SC2001  # strip the colours kubeadm prints
        printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' | tail -n 12
        return 1
    fi
    # shellcheck disable=SC2001
    printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '\[WARNING' | tail -n 4 | while read -r l; do warn "$l"; done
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
    check "systemd delegates the containerd unit" -- test "$(systemctl show -p Delegate --value containerd.service)" = yes
    check "no swap for the kubelet (/proc/swaps empty, memory.swap.max = 0)" -- no_swap_for_kubelet
    check "systemd stops a unit after $MASTER_STOP_TIMEOUT at most (so a master stops within it)" -- systemd_stop_timeout

    info "container runtime"
    check "containerd is active" -- systemctl is-active --quiet containerd
    check "containerd $(containerd --version | awk '{print $3}') is 2.x (kubelet 1.38+ drops 1.x)" -- sh -c 'containerd --version | grep -q "containerd *v2\."'
    check "CRI answers over the containerd socket (crictl)" -- crictl info
    check "cgroup driver is systemd (SystemdCgroup = true)" -- test "$(runc_options)" = true
    check "snapshotter is overlayfs" -- cri_snapshotter
    check "containerd + runc create and destroy a pod sandbox" -- sandbox_roundtrip

    info "network stack"
    check "net.ipv4.ip_forward = 1" -- test "$(cat /proc/sys/net/ipv4/ip_forward)" = 1
    check "net.bridge.bridge-nf-call-iptables = 1" -- test "$(cat /proc/sys/net/bridge/bridge-nf-call-iptables)" = 1
    info "  iptables -> $(readlink -f "$(command -v iptables)"), ip6tables -> $(readlink -f "$(command -v ip6tables)")"
    check "iptables and ip6tables resolve to xtables-nft-multi (the backend host/k8s-modules.conf is for)" -- uses_nft_backend
    check "IPv4+IPv6 filter/nat/mangle/raw rules with the matches kube-proxy and Calico use" -- iptables_roundtrip
    check "conntrack tracks a flow and is readable over netlink" -- conntrack_works
    check "registry.k8s.io reachable" -- reachable https://registry.k8s.io/v2/
    check "ghcr.io reachable (kube-vip)" -- reachable https://ghcr.io/v2/
    check "quay.io reachable (Calico)" -- reachable https://quay.io/v2/

    info "node capacity and storage"
    check ">= 2 CPUs" -- ge "$(nproc)" 2
    check ">= 1700 MiB RAM ($(mem_mib) MiB)" -- ge "$(mem_mib)" 1700
    check ">= 10 GiB free under /var/lib" -- ge "$(df_free_gib /var/lib)" 10
    p99=$(etcd_fsync_p99_ms)
    max_fsync=${ETCD_FSYNC_MAX_MS:-10}
    if [ "$max_fsync" -eq 0 ]; then
        info "  etcd fsync on /var/lib/etcd: 99th percentile ${p99} ms (ETCD_FSYNC_MAX_MS=0, warn-only)"
    else
        check "etcd fsync on /var/lib/etcd: 99th percentile ${p99} ms (threshold ${max_fsync} ms; etcd logs 'slow fsync' above 10 ms)" \
            -- awk -v v="$p99" -v m="$max_fsync" 'BEGIN { exit !(v < m) }'
    fi
    check "/lib/modules exists (kube-proxy and calico-node bind-mount it; runc needs the source)" -- test -d /lib/modules

    info "Kubernetes packages"
    check "kubelet, kubeadm, kubectl are $K8S_VERSION" -- versions_match
    check "containerd.io, kubelet, kubeadm, kubectl are held (no accidental upgrades)" -- held
    check "kubeadm init preflight passes${IGNORE_PREFLIGHT_ERRORS:+, ignoring $IGNORE_PREFLIGHT_ERRORS}" -- kubeadm_preflight
    check_done
}
