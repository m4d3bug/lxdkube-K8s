# Helpers shared by the validation stages. Requires lib/common.sh and lib/cluster.sh.
# shellcheck shell=bash

NS=lxdkube-validate            # namespace for everything validation creates; deleted on exit
WATCH_PID=
WATCH_LOG=$STATE/validate-vip.log

# kctl [--] ARGS... -> kubectl with the admin kubeconfig, on the first controller that answers.
# k0s writes localhost:6443 into admin.conf, so --server forces every call through the VIP.
kctl() {
    local name
    [ "${1:-}" != -- ] || shift
    for name in "${NODE_NAMES[@]}"; do
        if running "$name"; then
            in_node "$name" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf \
                --server "https://$VIP:6443" --request-timeout=5s "$@" && return 0
        fi
    done
    return 1
}

# etcdctl_in NAME ARG... -> etcdctl against the k0s-managed etcd member on NAME. k0s 1.37
# ships etcd (the server) but no etcdctl binary; the etcd container image provides the
# client, mounted read-only, talking to the local etcd over its unix-sidecar-free TLS
# endpoint on 127.0.0.1:2379 with the controller's own client certificate.
etcdctl_in() {
    local name=$1
    shift
    in_node "$name" -- sh -c '
        test -x /var/lib/k0s/bin/etcdctl && exec /var/lib/k0s/bin/etcdctl --command-timeout=1s --endpoints=https://127.0.0.1:2379 \
            --cacert=/var/lib/k0s/pki/etcd/ca.crt --cert=/var/lib/k0s/pki/etcd/server.crt \
            --key=/var/lib/k0s/pki/etcd/server.key "$@" || exit 42' _ "$@"
}

# etcd_any ARG... -> the first controller whose etcd member answers.
etcd_any() {
    local name
    for name in "${NODE_NAMES[@]}"; do
        running "$name" || continue
        etcdctl_in "$name" "$@" && return 0
    done
    return 1
}

# Member and cluster IDs are unsigned 64-bit numbers: too large for jq's floats. Quote them
# in the JSON text before jq sees them.
etcd_json() { sed -E 's/(:[[:space:]]*)([0-9]{15,})/\1"\2"/g'; }

# etcd_json is applied first, so the IDs are strings here. An unreachable member yields "".
etcd_leader() { { etcdctl_in "$1" endpoint status -w json 2>/dev/null || true; } | etcd_json | jq -r '(.[0].Status.leader // empty) | tostring'; }
etcd_term() { { etcdctl_in "$1" endpoint status -w json 2>/dev/null || true; } | etcd_json | jq -r '(.[0].Status.raftTerm // empty) | tostring'; }

# voting_members -> "kcp1 kcp2 kcp3" (sorted); empty when no member answers.
voting_members() { { etcd_any member list -w json 2>/dev/null || true; } | etcd_json | jq -r '(.members // []) | map(select((.isLearner // false) == false) | .name) | sort | join(" ")'; }

# member_id NAME -> ID of the etcd member NAME (decimal, as etcdctl prints it).
member_id() { { etcd_any member list -w json 2>/dev/null || true; } | etcd_json | jq -r --arg n "$1" '(.members // [])[] | select(.name == $n) | .ID' | tr -d '"'; }

# raft_leader_is NAME -> NAME leads raft.
raft_leader_is() { [ -n "$(member_id "$1")" ] && [ "$(etcd_leader "$1")" = "$(member_id "$1")" ]; }

# leader_name LEADER_ID -> name of the member with that ID
leader_name() { { etcd_any member list -w json 2>/dev/null || true; } | etcd_json | jq -r --arg id "$1" '(.members // [])[] | select(.ID == $id) | .name'; }

# vip_ok -> the API answers /readyz through the VIP. k0s disables anonymous auth, so the probe
# authenticates with a controller's admin.conf (server overridden to the VIP).
vip_ok() {
    local name
    for name in "${NODE_NAMES[@]}"; do
        running "$name" || continue
        [ "$(in_node "$name" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf \
            --server "https://$VIP:6443" --request-timeout=2s get --raw=/readyz 2>/dev/null)" = ok ] && return 0
    done
    return 1
}

# vip_left NAME -> the VIP is on exactly one controller, not on NAME, and answers there. After
# the VRRP hold timer expires, the backup takes over, and
# for those seconds the host's ARP entry flips between the two.
vip_left() {
    local holders
    holders=$(vip_holders)
    [ "$(wc -w <<<"$holders")" -eq 1 ] && [ "$holders" != "$1" ] && vip_ok
}

# vip_holders -> the controllers that carry the VIP on NODE_INTERFACE (normally exactly one).
vip_holders() {
    local name
    for name in "${NODE_NAMES[@]}"; do
        running "$name" || continue
        if in_node "$name" -- ip -4 -o addr show dev "$NODE_INTERFACE" 2>/dev/null | grep -q "inet $VIP/"; then echo "$name"; fi
    done
}
node_mac() { in_node "$1" -- cat "/sys/class/net/$NODE_INTERFACE/address"; }

# vip_neighbor_mac -> the MAC the host's ARP cache associates with the VIP.
vip_neighbor_mac() { ip neigh show "$VIP" dev "$BRIDGE" | awk '{for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i + 1)}' | head -n 1; }

# start_watch -> in the background, probe the API through the VIP every 0.5 s into WATCH_LOG.
start_watch() {
    rm -f "$WATCH_LOG"
    (
        while :; do
            if vip_ok; then echo "$EPOCHREALTIME ok"; else echo "$EPOCHREALTIME fail"; fi
            sleep 0.5
        done >>"$WATCH_LOG"
    ) &
    WATCH_PID=$!
}

# stop_watch -> the longest stretch, in seconds, during which the API through the VIP did not answer.
stop_watch() {
    [ -n "$WATCH_PID" ] || { echo 0; return; }
    kill "$WATCH_PID" 2>/dev/null
    wait "$WATCH_PID" 2>/dev/null || true
    WATCH_PID=
    vip_gap "$WATCH_LOG"
}

# vip_gap [FILE [SINCE]] -> seconds between the last successful probe before a run of failed
# probes and the first successful one after it: the longest such gap among the gaps that ended
# at or after SINCE (an $EPOCHREALTIME value); 0 if no probe failed.
vip_gap() {
    awk -v since="${2:-}" '
        function flush() {
            if (failed && lastok != "" && t - lastok > gap && (since == "" || t >= since)) gap = t - lastok
            failed = 0
        }
        { t = $1; if ($2 == "ok") { flush(); lastok = t } else { seen = 1; failed = 1 } }
        END { flush(); printf "%.1f", (seen ? gap : 0) }' "${1:-/dev/stdin}"
}

# within SECONDS COMMAND... -> poll COMMAND every 0.5 s; non-zero if it has not succeeded after SECONDS.
within() {
    local limit=$1 deadline
    shift
    deadline=$((SECONDS + limit))
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.5
    done
}

# node_healthy [NAME] [SINCE] -> the controller is up as a node: container running, Node Ready,
# every kube-system pod on it Running and Ready, its etcd member answering. With SINCE (an RFC
# 3339 UTC time) all of it must be from after SINCE: the kubelet has renewed the node lease, and
# every pod has become Ready again, so a status left over from before a restart does not count.
node_healthy() {
    local name=$1 since=${2:-} pods
    running "$name" || return 1
    if [ -n "$since" ]; then
        [[ $(kctl -n kube-node-lease get lease "$name" -o 'jsonpath={.spec.renewTime}' 2>/dev/null) > "$since" ]] || return 1
    fi
    [ "$(kctl get node "$name" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] || return 1
    pods=$(kctl -n kube-system get pods --field-selector "spec.nodeName=$name" -o json 2>/dev/null) || return 1
    [ -n "$pods" ] || return 1
    [ "$(jq -r --arg since "$since" '
        [.items[]
         | select(.status.phase != "Running"
                  or ([.status.containerStatuses[]? | select(.ready)] | length) != (.spec.containers | length)
                  or ($since != "" and (([.status.conditions[]? | select(.type == "Ready") | .lastTransitionTime] | first // "") <= $since)))]
        | length' <<<"$pods" 2>/dev/null)" = 0 ] || return 1
    etcdctl_in "$name" endpoint health >/dev/null 2>&1
}

# wait_healthy NAME TIMEOUT [SINCE] [START] -> seconds (from START, else from now) until
# node_healthy; non-zero on timeout.
wait_healthy() {
    local start=${4:-$EPOCHREALTIME}
    until node_healthy "$1" "${3:-}"; do
        elapsed "$start" | awk -v l="$2" '{ exit !($1 < l) }' || return 1
        sleep 2
    done
    elapsed "$start"
}

# write_on_survivor KEY VICTIM -> create a ConfigMap on a controller other than VICTIM, through that
# controller's own apiserver address, and read it from another one. Needs no VIP and no VICTIM.
write_on_survivor() {
    local key=$1 victim=$2 i writer=-1 reader=-1
    for i in "${!NODE_NAMES[@]}"; do
        [ "${NODE_NAMES[i]}" != "$victim" ] || continue
        running "${NODE_NAMES[i]}" || continue
        if [ "$writer" -ge 0 ]; then reader=$i; else writer=$i; fi
    done
    [ "$reader" -ge 0 ] || return 1
    in_node "${NODE_NAMES[writer]}" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf --request-timeout=5s \
        --server "https://${NODE_IPS[writer]}:6443" -n "$NS" create configmap "$key" --from-literal=ok=yes >/dev/null 2>&1 || return 1
    [ "$(in_node "${NODE_NAMES[reader]}" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf --request-timeout=5s \
        --server "https://${NODE_IPS[reader]}:6443" -n "$NS" get configmap "$key" -o 'jsonpath={.data.ok}' 2>/dev/null)" = yes ]
}

# etcd_pid NAME -> PID of the k0s-managed etcd process on NAME.
etcd_pid() { in_node "$1" -- pgrep -f '/var/lib/k0s/bin/etcd' | head -n 1; }

# write_through_vip KEY -> create a ConfigMap through the VIP, then read it from the apiserver of
# another controller by its own address: the write is in etcd, not just in one apiserver's memory.
write_through_vip() {
    local key=$1 i name
    kctl -n "$NS" create configmap "$key" --from-literal=ok=yes >/dev/null 2>&1 || return 1
    for i in "${!NODE_NAMES[@]}"; do
        name=${NODE_NAMES[i]}
        running "$name" || continue
        if [ "$(in_node "$name" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf --request-timeout=5s \
            --server "https://${NODE_IPS[i]}:6443" -n "$NS" get configmap "$key" -o 'jsonpath={.data.ok}' 2>/dev/null)" = yes ]; then
            return 0
        fi
    done
    return 1
}

# lease_holders_ready NAME -> kube-scheduler and kube-controller-manager static pods on NAME
# are Running and Ready. The VIP holder is not probed here: k0s's keepalived runs inside the
# k0s controller process, not as a pod.
lease_holders_ready() {
    local pods
    pods=$(kctl -n kube-system get pods --field-selector "spec.nodeName=$1" -o json 2>/dev/null) || return 1
    [ "$(jq -r '
        [.items[] | select(.metadata.name | test("^(kube-scheduler|kube-controller-manager)-"))] as $all
        | [$all[] | select(.status.phase == "Running"
                           and ([.status.containerStatuses[]? | select(.ready)] | length) == (.spec.containers | length))]
        | length == 2 and ($all | length) == 2' <<<"$pods" 2>/dev/null)" = true ]
}

# same_value A B C -> all three arguments are equal and not empty.
same_value() {
    [ -n "$1" ] && [ "$1" = "$2" ] && [ "$2" = "$3" ] && return 0
    echo "got: '$1' '$2' '$3'"
    return 1
}

# under VALUE LIMIT WHAT -> VALUE is below LIMIT.
under() {
    awk -v v="$1" -v l="$2" 'BEGIN { exit !(v < l) }' || { echo "$3: $1 s, limit $2 s"; return 1; }
}
