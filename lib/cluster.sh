# Cluster parameters and helpers shared by every stage. Requires lib/common.sh.
# shellcheck shell=bash

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ENV_FILE=${LXC_K0S_ENV:-$ROOT/cluster.env}
[ -f "$ENV_FILE" ] || die "parameters file not found: $ENV_FILE"

# shellcheck source=../cluster.env disable=SC1091
. "$ENV_FILE"

: "${BRIDGE:?}" "${BRIDGE_CIDR:?}" "${BRIDGE_DHCP_RANGE:?}" "${STORAGE_POOL:?}" "${STORAGE_DRIVER:?}"
: "${STORAGE_SOURCE=}" "${STORAGE_SIZE:?}" "${IMAGE:?}" "${VIP:?}" "${NODE_INTERFACE:?}" "${MASTER_CPU:?}" "${MASTER_MEMORY:?}"
: "${POD_CIDR:?}" "${SERVICE_CIDR:?}" "${DNS_DOMAIN:?}" "${IGNORE_PREFLIGHT_ERRORS=}"
: "${NETCHECK_IMAGE:?}"
: "${MASTER_STOP_TIMEOUT:?}"
[[ $MASTER_STOP_TIMEOUT =~ ^[0-9]+(ms|s|min|h)?$ ]] || die "MASTER_STOP_TIMEOUT must be a systemd duration such as 20s, got '$MASTER_STOP_TIMEOUT'"

# k0s distribution. The kubeadm pins (K8S_VERSION, CONTAINERD_VERSION, KUBE_VIP_VERSION,
# CALICO_VERSION, CALICO_MANIFEST_SHA256) apply to the kubeadm backend on the main branch only.
: "${K0S_VERSION:?}" "${K0S_SHA256:?}"
[[ $K0S_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "K0S_SHA256 must be a 64-char SHA-256, got '$K0S_SHA256'"
: "${K0S_VRRP_PASS:=lxck0s}" "${K0S_VRRP_ID:=51}"
: "${CLUSTER_NAME:=lxc-k0s}" "${BASE_DOMAIN:=m4d3bug.com}"
: "${API_DOMAIN:=api.lxc-k0s.m4d3bug.com}" "${API_INT_DOMAIN:=api-int.lxc-k0s.m4d3bug.com}" "${APPS_DOMAIN:=apps.lxc-k0s.m4d3bug.com}"
[[ $K0S_VRRP_PASS =~ ^[0-9A-Za-z]{1,8}$ ]] || die "K0S_VRRP_PASS must be 1-8 alphanumerics (keepalived auth_pass), got '$K0S_VRRP_PASS'"
[[ $K0S_VRRP_ID =~ ^[0-9]+$ ]] && [ "$K0S_VRRP_ID" -ge 1 ] && [ "$K0S_VRRP_ID" -le 255 ] \
    || die "K0S_VRRP_ID must be 1-255, got '$K0S_VRRP_ID'"
# k0s API surfaces: the data plane (6443), the controller join API (9443), konnectivity
# agents (8132, plus its admin port 8133) and the keepalived userspace proxy (6444).
K0S_API_PORT=${K0S_API_PORT:-6443}
K0S_JOIN_PORT=${K0S_JOIN_PORT:-9443}

LXC=${LXC:-incus}
ETCD_FSYNC_MAX_MS=${ETCD_FSYNC_MAX_MS:-10}
[[ $ETCD_FSYNC_MAX_MS =~ ^[0-9]+$ ]] || die "ETCD_FSYNC_MAX_MS must be an integer (ms, or 0 for warn-only), got '$ETCD_FSYNC_MAX_MS'"

PVE_UNPRIVILEGED=${PVE_UNPRIVILEGED:-1}
PVE_DISK_SIZE=${PVE_DISK_SIZE:-24}
PVE_GATEWAY=${PVE_GATEWAY:-${BRIDGE_CIDR%/*}}
PVE_NAMESERVER=${PVE_NAMESERVER:-$PVE_GATEWAY}

is_pve() { [ "$LXC" = pve ]; }

# MASTERS=("name=ipv4" ...) -> NODE_NAMES[i] / NODE_IPS[i]
NODE_NAMES=()
NODE_IPS=()
for pair in "${MASTERS[@]}"; do
    if [[ ! $pair =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?)=([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
        die "MASTERS entries must look like name=ipv4, got '$pair'"
    fi
    NODE_NAMES+=("${BASH_REMATCH[1]}")
    NODE_IPS+=("${BASH_REMATCH[3]}")
done
[ "${#NODE_NAMES[@]}" -eq 3 ] || die "etcd quorum needs exactly 3 masters, got ${#NODE_NAMES[@]}"

# Workers are optional, but every stage (not only create-workers) needs their names for routing.
if [ "${WORKERS+x}" = x ]; then
    WORKER_NAMES=()
    WORKER_IPS=()
    for pair in "${WORKERS[@]}"; do
        if [[ ! $pair =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?)=([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
            die "WORKERS entries must look like name=ipv4, got '$pair'"
        fi
        WORKER_NAMES+=("${BASH_REMATCH[1]}")
        WORKER_IPS+=("${BASH_REMATCH[3]}")
    done
fi

if is_pve; then
    [ "${#PVE_HOSTS[@]}" -eq 3 ] 2>/dev/null || PVE_HOSTS=("local" "local" "local")
    if [ -z "${PVE_EXTRA_HOSTS+x}" ]; then PVE_EXTRA_HOSTS=(); fi
    [ "${#PVE_CTIDS[@]}" -eq 3 ] 2>/dev/null || die "PVE_CTIDS must list 3 container IDs matching MASTERS"
    for ctid in "${PVE_CTIDS[@]}"; do
        [[ $ctid =~ ^[0-9]+$ ]] || die "PVE_CTIDS entries must be numeric VMIDs, got '$ctid'"
    done
fi

# All cluster addresses must sit in the bridge's subnet.
ipv4_to_int() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    echo $(((a << 24) | (b << 16) | (c << 8) | d))
}
in_bridge_subnet() {
    local net=${BRIDGE_CIDR%/*} bits=${BRIDGE_CIDR#*/}
    local mask=$((bits == 0 ? 0 : (0xffffffff << (32 - bits)) & 0xffffffff))
    [ $(( $(ipv4_to_int "$1") & mask )) -eq $(( $(ipv4_to_int "$net") & mask )) ]
}
for ip in "$VIP" "${NODE_IPS[@]}"; do
    in_bridge_subnet "$ip" || die "$ip is outside $BRIDGE_CIDR"
done
[ "${#NODE_IPS[@]}" -eq "$(printf '%s\n' "${NODE_IPS[@]}" | sort -u | wc -l)" ] || die "master IPs must be unique"
# FIRST is the node the bootstrap starts from (read by the stage scripts).
# shellcheck disable=SC2034
FIRST=${NODE_NAMES[0]}
STATE=/var/lib/lxc-k0s   # host-side state: logs, admin.conf, bootstrap secrets

# HOST_MODULES: the kernel modules of host/k8s-modules.conf, on one line. Read by the host
# preflight and by `lxc-k0s validate`.
# shellcheck disable=SC2034
HOST_MODULES=$(sed -e 's/#.*//' "$ROOT/host/k8s-modules.conf" | tr -s '[:space:]' ' ')

# int_to_ipv4 N -> dotted quad (inverse of ipv4_to_int).
int_to_ipv4() { echo "$(($1 >> 24 & 255)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"; }

# memory_mib VALUE -> integer MiB for PVE `pct create --memory` (accepts 4GiB, 4G, 4096MiB, 4096).
memory_mib() {
    awk -v s="$1" 'BEGIN {
        if (s ~ /^[0-9]+(GiB|G)$/) { gsub(/(GiB|G)$/, "", s); print s * 1024 }
        else if (s ~ /^[0-9]+(MiB|M)$/) { gsub(/(MiB|M)$/, "", s); print s + 0 }
        else if (s ~ /^[0-9]+$/) { print s + 0 }
        else exit 1
    }' || die "invalid memory size '$1'"
}

node_index() {
    local i
    for i in "${!NODE_NAMES[@]}"; do
        if [ "${NODE_NAMES[i]}" = "$1" ]; then echo "$i"; return 0; fi
    done
    die "unknown master '$1'"
}

pve_host_of() { echo "${PVE_HOSTS[$(node_index "$1")]}"; }
pve_ctid_of() { echo "${PVE_CTIDS[$(node_index "$1")]}"; }

pve_unique_hosts() {
    local h seen=""
    for h in "${PVE_HOSTS[@]}" "${PVE_EXTRA_HOSTS[@]}"; do
        case " $seen " in *" $h "*) continue ;; esac
        seen="$seen $h"
        echo "$h"
    done
}

# host_run HOST COMMAND... -> run COMMAND on local host or via root SSH to remote PVE host.
host_run() {
    local host=$1 qargs
    shift
    if [ "$host" = local ]; then
        "$@"
    else
        qargs=$(printf '%q ' "$@")
        ssh -o BatchMode=yes "root@$host" "$qargs"
    fi
}

# host_push_file HOST LOCAL REMOTE -> copy a file to local path or remote PVE host.
host_push_file() {
    local host=$1 src=$2 dst=$3
    if [ "$host" = local ]; then
        cp "$src" "$dst"
    else
        scp -q "$src" "root@$host:$dst"
    fi
}

# pve_pct NAME ARGS... -> run `pct <ARGS...> <CTID>` on the PVE host owning NAME.
pve_pct() {
    local name=$1 host ctid
    shift
    host=$(pve_host_of "$name")
    ctid=$(pve_ctid_of "$name")
    host_run "$host" pct "$@" "$ctid"
}

# pve_ha_host CTID -> current HA node, or nothing before HA registration/on non-PVE hosts.
pve_ha_host() {
    local ctid=$1 host
    command -v ha-manager >/dev/null 2>&1 || return 1
    host=$(ha-manager status 2>/dev/null | awk -v sid="ct:$ctid" \
        '$1 == "service" && $2 == sid { gsub(/[(),]/, "", $3); print $3; exit }')
    [ -n "$host" ] || return 1
    printf '%s\n' "$host"
}

# pve_pct_any NAME ARGS... -> like pve_pct, but NAME may also be a worker (WORKER_NAMES/
# WORKER_PVE_HOSTS/WORKER_PVE_CTIDS, declared by create-workers). Controllers win on a
# name collision. HA's current placement wins over the initial creation layout.
pve_pct_any() {
    local name=$1 host ctid
    shift
    read -r host ctid <<<"$(node_location "$name")"
    host_run "$host" pct "$@" "$ctid"
}

# ic ARGS... -> run the container manager CLI (Incus/LXD only).
ic() { "$LXC" "$@"; }

# in_node NAME [--] COMMAND... -> run COMMAND inside container NAME (controller or worker).
in_node() {
    local name=$1 host ctid qargs
    shift
    [ "${1:-}" != -- ] || shift
    if is_pve; then
        read -r host ctid <<<"$(node_location "$name")"
        if [ "$host" = local ]; then
            pct exec "$ctid" -- "$@"
        else
            qargs=$(printf '%q ' "$@")
            ssh -o BatchMode=yes "root@$host" "pct exec $ctid -- $qargs"
        fi
    else
        "$LXC" exec "$name" -- "$@"
    fi
}

# node_location NAME -> prints "HOST CTID" for a controller or a worker.
node_location() {
    local name=$1 host='' ctid='' ha_host i
    if [ "${WORKER_NAMES+x}" = x ]; then
        for i in "${!WORKER_NAMES[@]}"; do
            if [ "${WORKER_NAMES[i]}" = "$name" ]; then
                host=${PVE_WORKER_HOSTS[i]}
                ctid=${PVE_WORKER_CTIDS[i]}
                break
            fi
        done
    fi
    if [ -z "$ctid" ]; then
        host=$(pve_host_of "$name")
        ctid=$(pve_ctid_of "$name")
    fi
    if is_pve; then
        ha_host=$(pve_ha_host "$ctid" 2>/dev/null || true)
        [ -z "$ha_host" ] || host=$ha_host
    fi
    printf '%s %s\n' "$host" "$ctid"
}

# push_file NAME LOCAL REMOTE -> copy a file into container NAME (quietly).
push_file() {
    local name=$1 src=$2 dst=$3 host ctid tmp
    if is_pve; then
        read -r host ctid <<<"$(node_location "$name")"
        if [ "$host" = local ]; then
            pct push "$ctid" "$src" "$dst" >/dev/null 2>&1 || die "failed to push $src into $name:$dst"
        else
            tmp="/tmp/.lxc-k0s-push-${ctid}-$$"
            if ! (scp -q "$src" "root@$host:$tmp" >/dev/null 2>&1 \
                && ssh -o BatchMode=yes "root@$host" "pct push $ctid $(printf '%q' "$tmp") $(printf '%q' "$dst") && rm -f $(printf '%q' "$tmp")" >/dev/null 2>&1); then
                die "failed to push $src into $name:$dst"
            fi
        fi
    else
        "$LXC" file push "$src" "$name$dst" >/dev/null 2>&1 || die "failed to push $src into $name:$dst"
    fi
}

# pull_file NAME REMOTE LOCAL -> copy a file out of container NAME (quietly).
pull_file() {
    local name=$1 src=$2 dst=$3 host ctid tmp
    if is_pve; then
        read -r host ctid <<<"$(node_location "$name")"
        if [ "$host" = local ]; then
            pct pull "$ctid" "$src" "$dst" >/dev/null 2>&1 || die "failed to pull $name:$src"
        else
            tmp="/tmp/.lxc-k0s-pull-${ctid}-$$"
            if ! (ssh -o BatchMode=yes "root@$host" "pct pull $ctid $(printf '%q' "$src") $(printf '%q' "$tmp")" >/dev/null 2>&1 \
                && scp -q "root@$host:$tmp" "$dst" >/dev/null 2>&1 \
                && ssh -o BatchMode=yes "root@$host" "rm -f $(printf '%q' "$tmp")" >/dev/null 2>&1); then
                die "failed to pull $name:$src"
            fi
        fi
    else
        "$LXC" file pull "$name$src" "$dst" >/dev/null 2>&1 || die "failed to pull $name$src"
    fi
}

# push_node_tree NAME IP -> put node/ + lib/common.sh and the per-node environment in place.
push_node_tree() {
    local name=$1 ip=$2
    in_node "$name" -- mkdir -p /etc/lxc-k0s /opt/lxc-k0s
    cat >"$STATE/node-$name.env" <<EOF
NODE_NAME=$name
NODE_IP=$ip
VIP=$VIP
K0S_VERSION=$K0S_VERSION
K0S_SHA256=$K0S_SHA256
POD_CIDR=$POD_CIDR
SERVICE_CIDR=$SERVICE_CIDR
DNS_DOMAIN=$DNS_DOMAIN
IGNORE_PREFLIGHT_ERRORS=$IGNORE_PREFLIGHT_ERRORS
MASTER_STOP_TIMEOUT=$MASTER_STOP_TIMEOUT
ETCD_FSYNC_MAX_MS=$ETCD_FSYNC_MAX_MS
EOF
    push_file "$name" "$STATE/node-$name.env" /etc/lxc-k0s/node.env
    if is_pve; then
        local host ctid
        host=$(pve_host_of "$name")
        ctid=$(pve_ctid_of "$name")
        if [ "$host" = local ]; then
            tar -C "$ROOT" -cf - node lib/common.sh | pct exec "$ctid" -- tar -C /opt/lxc-k0s -xf - --strip-components=1
        else
            tar -C "$ROOT" -cf - node lib/common.sh | ssh -o BatchMode=yes "root@$host" "pct exec $ctid -- tar -C /opt/lxc-k0s -xf - --strip-components=1"
        fi
    else
        tar -C "$ROOT" -cf - node lib/common.sh | "$LXC" exec "$name" -- tar -C /opt/lxc-k0s -xf - --strip-components=1
    fi
}

# sync_kernel_config NAME -> copy the PVE host's /boot/config-$(uname -r) into the CT rootfs.
# The Incus backend still bind-mounts /boot read-only; PVE avoids a host-local bind mount so
# pct migrate / HA relocation is allowed.
sync_kernel_config() {
    local name=$1 host ctid
    is_pve || return 0
    host=$(pve_host_of "$name")
    ctid=$(pve_ctid_of "$name")
    host_run "$host" sh -c 'k="config-$(uname -r)"; pct push "$1" "/boot/$k" "/boot/$k" >/dev/null && pct exec "$1" -- chmod 0444 "/boot/$k"' _ "$ctid"
}

# node_exec NAME SCRIPT ARGS... -> run a script shipped in node/ inside container NAME.
node_exec() {
    local name=$1 script=$2
    shift 2
    in_node "$name" -- env LXDKUBE_NODE_ENV=/etc/lxc-k0s/node.env bash "/opt/lxc-k0s/$script" "$@"
}

# for_each_node_parallel LOG_PREFIX COMMAND NAME ARGS...
#   Runs COMMAND (a shell function) for every master in the background with NAME and IP set,
#   each logging to $STATE/LOG_PREFIX-<name>.log. Returns non-zero if any master failed,
#   after printing the tail of each failed log.
for_each_node_parallel() {
    local prefix=$1 fn=$2 i pids=() failed=0
    shift 2
    for i in "${!NODE_NAMES[@]}"; do
        NAME=${NODE_NAMES[i]}
        # NAME and IP are the arguments the callee reads.
        # shellcheck disable=SC2034,SC2153
        IP=${NODE_IPS[i]}
        # shellcheck disable=SC2153
        "$fn" "$@" >"$STATE/$prefix-$NAME.log" 2>&1 &
        pids+=($!)
    done
    for i in "${!NODE_NAMES[@]}"; do
        if ! wait "${pids[i]}"; then
            failed=1
            warn "$prefix failed on ${NODE_NAMES[i]} (tail of $STATE/$prefix-${NODE_NAMES[i]}.log):"
            tail -n 15 "$STATE/$prefix-${NODE_NAMES[i]}.log" | sed 's/^/    /' >&2
        fi
    done
    return "$failed"
}

require_pve() {
    local h
    for h in $(pve_unique_hosts); do
        host_run "$h" command -v pct >/dev/null 2>&1 || die "pct not found on PVE host '$h'"
        host_run "$h" pvesm status >/dev/null 2>&1 || die "pvesm unreachable on PVE host '$h'"
    done
}

# require_incus -> fail unless the container manager answers.
require_incus() {
    if is_pve; then
        require_pve
        return
    fi
    command -v "$LXC" >/dev/null || die "$LXC CLI not found: run 'lxc-k0s incus-init' first (or install Incus)"
    "$LXC" storage list >/dev/null 2>&1 || die "$LXC daemon unreachable: run 'lxc-k0s incus-init' first"
}

# running NAME -> true if container NAME exists and is running. NAME is looked up in
# NODE_NAMES (controllers) first, then in WORKER_NAMES (workers, set by create-workers).
running() {
    if is_pve; then
        [ "$(pve_pct_any "$1" status 2>/dev/null | awk '{print $2}')" = "running" ]
    else
        [ "$("$LXC" list --format csv -c s "$1" 2>/dev/null)" = "RUNNING" ]
    fi
}

node_exists() {
    if is_pve; then pve_pct_any "$1" config >/dev/null 2>&1; else "$LXC" info "$1" >/dev/null 2>&1; fi
}

node_start() {
    if is_pve; then pve_pct_any "$1" start >/dev/null; else "$LXC" start "$1" >/dev/null; fi
}

node_stop() {
    if is_pve; then pve_pct_any "$1" shutdown >/dev/null; else "$LXC" stop "$1" >/dev/null; fi
}

node_stop_force() {
    if is_pve; then pve_pct_any "$1" stop >/dev/null; else "$LXC" stop --force "$1" >/dev/null; fi
}

node_restart() {
    if is_pve; then pve_pct_any "$1" reboot >/dev/null; else "$LXC" restart "$1" >/dev/null; fi
}

node_delete() {
    if is_pve; then
        local host ctid
        read -r host ctid <<<"$(node_location "$1")"
        if running "$1"; then host_run "$host" pct stop "$ctid" >/dev/null; fi
        host_run "$host" pct destroy "$ctid" --purge >/dev/null
    else
        "$LXC" delete --force "$1"
    fi
}
