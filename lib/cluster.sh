# Cluster parameters and helpers shared by every stage. Requires lib/common.sh.
# shellcheck shell=bash

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ENV_FILE=${LXDKUBE_ENV:-$ROOT/cluster.env}
[ -f "$ENV_FILE" ] || die "parameters file not found: $ENV_FILE"

# shellcheck source=../cluster.env disable=SC1091
. "$ENV_FILE"

: "${BRIDGE:?}" "${BRIDGE_CIDR:?}" "${BRIDGE_DHCP_RANGE:?}" "${STORAGE_POOL:?}" "${STORAGE_DRIVER:?}"
: "${STORAGE_SOURCE=}" "${STORAGE_SIZE:?}" "${IMAGE:?}" "${VIP:?}" "${NODE_INTERFACE:?}" "${MASTER_CPU:?}" "${MASTER_MEMORY:?}"
: "${K8S_VERSION:?}" "${CONTAINERD_VERSION:?}" "${KUBE_VIP_VERSION:?}" "${CALICO_VERSION:?}"
: "${CALICO_MANIFEST_SHA256:?}" "${NETCHECK_IMAGE:?}" "${POD_CIDR:?}" "${SERVICE_CIDR:?}" "${DNS_DOMAIN:?}" "${IGNORE_PREFLIGHT_ERRORS=}"
: "${MASTER_STOP_TIMEOUT:?}"
[[ $MASTER_STOP_TIMEOUT =~ ^[0-9]+(ms|s|min|h)?$ ]] || die "MASTER_STOP_TIMEOUT must be a systemd duration such as 20s, got '$MASTER_STOP_TIMEOUT'"
CALICO_MANIFEST_URL=${CALICO_MANIFEST_URL:-https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml}
CALICO_IMAGE_PREFIX=${CALICO_IMAGE_PREFIX:-quay.io/calico}

LXC=${LXC:-incus}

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
STATE=/var/lib/lxdkube   # host-side state: logs, admin.conf, bootstrap secrets

# HOST_MODULES: the kernel modules of host/k8s-modules.conf, on one line. Read by the host
# preflight and by `lxdkube validate`.
# shellcheck disable=SC2034
HOST_MODULES=$(sed -e 's/#.*//' "$ROOT/host/k8s-modules.conf" | tr -s '[:space:]' ' ')

# int_to_ipv4 N -> dotted quad (inverse of ipv4_to_int).
int_to_ipv4() { echo "$(($1 >> 24 & 255)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"; }

# ic ARGS... -> run the container manager CLI.
ic() { "$LXC" "$@"; }

# in_node NAME [--] COMMAND... -> run COMMAND inside container NAME.
in_node() {
    local name=$1
    shift
    [ "${1:-}" != -- ] || shift
    "$LXC" exec "$name" -- "$@"
}

# push_file NAME LOCAL REMOTE -> copy a file into container NAME (quietly).
push_file() {
    "$LXC" file push "$2" "$1$3" >/dev/null 2>&1 || die "failed to push $2 into $1:$3"
}

# pull_file NAME REMOTE LOCAL -> copy a file out of container NAME (quietly).
pull_file() {
    "$LXC" file pull "$1$2" "$3" >/dev/null 2>&1 || die "failed to pull $1$2"
}

# push_node_tree NAME IP -> put node/ + lib/common.sh and the per-node environment in place.
push_node_tree() {
    local name=$1 ip=$2
    in_node "$name" -- mkdir -p /etc/lxdkube /opt/lxdkube
    cat >"$STATE/node-$name.env" <<EOF
NODE_NAME=$name
NODE_IP=$ip
VIP=$VIP
K8S_VERSION=$K8S_VERSION
CONTAINERD_VERSION=$CONTAINERD_VERSION
POD_CIDR=$POD_CIDR
SERVICE_CIDR=$SERVICE_CIDR
DNS_DOMAIN=$DNS_DOMAIN
IGNORE_PREFLIGHT_ERRORS=$IGNORE_PREFLIGHT_ERRORS
MASTER_STOP_TIMEOUT=$MASTER_STOP_TIMEOUT
EOF
    push_file "$name" "$STATE/node-$name.env" /etc/lxdkube/node.env
    tar -C "$ROOT" -cf - node lib/common.sh | "$LXC" exec "$name" -- tar -C /opt/lxdkube -xf - --strip-components=1
}

# node_exec NAME SCRIPT ARGS... -> run a script shipped in node/ inside container NAME.
node_exec() {
    local name=$1 script=$2
    shift 2
    in_node "$name" -- env LXDKUBE_NODE_ENV=/etc/lxdkube/node.env bash "/opt/lxdkube/$script" "$@"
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

# require_incus -> fail unless the daemon answers.
require_incus() {
    command -v "$LXC" >/dev/null || die "$LXC CLI not found: run 'lxdkube incus-init' first (or install Incus)"
    "$LXC" storage list >/dev/null 2>&1 || die "$LXC daemon unreachable: run 'lxdkube incus-init' first"
}

# running NAME -> true if container NAME exists and is running.
running() { [ "$("$LXC" list --format csv -c s "$1" 2>/dev/null)" = "RUNNING" ]; }
