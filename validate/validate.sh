#!/usr/bin/env bash
# lxc-k0s validate [STAGE...] -- prove what the cluster is built to guarantee.
#   etcd          3-member quorum; the leader's etcd process frozen: the survivors elect and commit
#   ha-vip        the VIP leaves a master that is stopped gracefully, then one that is killed
#   reboot        every master restarted in turn, with what must persist inside the container
#   post-reboot   after the HOST rebooted: everything is back on its own (run by hand)
#   connectivity  pod to pod across masters, ClusterIP Service, DNS
# No argument runs etcd, ha-vip, reboot and connectivity. Exit status is non-zero if any check
# fails. The stages stop masters and freeze etcd: run them on a cluster that may take that.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
. validate/lib.sh
require_root
require_incus
mkdir -p "$STATE"

# The etcd stage freezes the k0s-managed etcd process of a controller for FREEZE seconds.
# VIP_LIMIT is what the VIP is given to move, in every stage: keepalived's default advert
# interval is 1 s with a hold time of ~3 s, so about 20 s is the mechanism's own bound, and
# the rest is for a loaded host.
FREEZE=40
VIP_LIMIT=40
# MASTER_STOP_TIMEOUT in whole seconds ("20s", "90", "2min", "500ms", "1h").
STOP_TIMEOUT_S=$(awk -v t="$MASTER_STOP_TIMEOUT" 'BEGIN {
    if (t ~ /ms$/) v = t / 1000; else if (t ~ /h$/) v = substr(t, 1, length(t) - 1) * 3600
    else if (t ~ /min$/) v = substr(t, 1, length(t) - 3) * 60; else v = t + 0
    printf "%.0f", v }')

stages=("$@")
[ ${#stages[@]} -gt 0 ] || stages=(etcd ha-vip reboot connectivity)
# cluster_is_up -> every kube-system pod is Running and fully ready. Prints the ones that are not.
cluster_is_up() {
    local bad
    bad=$(kctl -n kube-system get pods --no-headers 2>/dev/null \
        | awk '$3 != "Running" { print; next } { split($2, a, "/"); if (a[1] != a[2]) print }')
    [ -z "$bad" ] || { printf '%s\n' "$bad" >&2; return 1; }
}

# settle [LIMIT] -> seconds until every kube-system pod is Running and fully ready; non-zero after LIMIT (default 180).
settle() {
    local limit=${1:-180} start=$EPOCHREALTIME
    until cluster_is_up 2>/dev/null; do
        elapsed "$start" | awk -v l="$limit" '{ exit !($1 < l) }' || return 1
        sleep 3
    done
    elapsed "$start"
}

# `post-reboot` is meant to run while the control plane is still coming up; everything else
# measures a running cluster, so it waits for one that is still settling and refuses a broken one.
case " ${stages[*]} " in
    *" post-reboot "*) ;;
    *)
        kctl get nodes >/dev/null 2>&1 || die "no control plane answers: run 'lxc-k0s bootstrap' first"
        if ! cluster_is_up; then
            info "kube-system is not fully up yet (listed above); waiting up to 60 s"
            settle 60 >/dev/null || die "kube-system is not fully up 60 s later; run 'lxc-k0s bootstrap'"
        fi
        ;;
esac

FAILED=0
# Nothing in here may fail: under `set -e` that would end the trap with a non-zero status, which
# becomes the exit status of a run that passed.
cleanup() {
    [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
    kctl delete namespace "$NS" --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ensure_namespace -> the namespace the stages write their probe objects into. Each run deletes
# it on exit, and the stages are often run one after the other: a namespace that is still
# terminating exists, but nothing can be created in it.
ensure_namespace() {
    local i
    for i in {1..30}; do
        [ "$(kctl get namespace "$NS" -o 'jsonpath={.status.phase}' 2>/dev/null)" != Terminating ] || { sleep 2; continue; }
        kctl get namespace "$NS" >/dev/null 2>&1 && return 0
        kctl create namespace "$NS" >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

run_stage() {  # run_stage LABEL FUNCTION
    local start=$EPOCHREALTIME
    info "=== $1"
    check_init
    "$2"
    check_done || FAILED=1
    info "    $1 took $(elapsed "$start") s"
}

# --- properties more than one stage asserts ----------------------------------------------------------------

# etcd_has_quorum -> members, leader and term as every member sees them. Sets LEADER_ID,
# LEADER_NODE and TERM.
etcd_has_quorum() {
    local name members leaders=() terms=()
    members=$(voting_members)
    check "etcd's voting members are exactly the three controllers" -- members_are_the_masters
    for name in "${NODE_NAMES[@]}"; do
        leaders+=("$(etcd_leader "$name" 2>/dev/null || true)")
        terms+=("$(etcd_term "$name" 2>/dev/null || true)")
    done
    LEADER_ID=${leaders[0]} TERM=${terms[0]}
    LEADER_NODE=$(leader_name "$LEADER_ID" 2>/dev/null || true)
    info "members: ${members:-none}; raft term ${TERM:-?}; leader: ${LEADER_NODE:-none}"
    check "every member reports the same leader" -- same_value "${leaders[@]}"
    check "every member is on the same raft term" -- same_value "${terms[@]}"
    check "that leader is one of the members" -- member_exists "$LEADER_ID"
    check "all three members are healthy (each committed a proposal)" -- all_members_healthy
    check "no etcd alarm is raised" -- no_etcd_alarm
}

members_are_the_masters() {
    local want
    want=$(printf '%s\n' "${NODE_NAMES[@]}" | sort | tr '\n' ' ')
    [ "${members:-}" = "${want% }" ] || { echo "members: ${members:-none}"; return 1; }
}
member_exists() { [ -n "$(leader_name "$1" 2>/dev/null)" ] || { echo "no member has ID ${1:-<empty>}"; return 1; }; }
all_members_healthy() {
    local name
    for name in "${NODE_NAMES[@]}"; do
        etcdctl_in "$name" endpoint health >/dev/null 2>&1 || { echo "$name: not healthy"; return 1; }
    done
}
no_etcd_alarm() {
    local out
    out=$(etcd_any alarm list 2>&1) || { echo "etcdctl alarm list failed: $out"; return 1; }
    [ -z "$out" ] || { echo "$out"; return 1; }
}

# vip_has_one_owner -> who carries the VIP, and that keepalived, the API and the host's ARP
# table agree. Sets HOLDER.
vip_has_one_owner() {
    local holders
    holders=$(vip_holders)
    HOLDER=${holders:-}
    check "exactly one controller carries the VIP $VIP (on $NODE_INTERFACE)" -- test "$(wc -w <<<"$holders")" -eq 1
    check "the API answers through the VIP" -- vip_ok
    check "the host's ARP entry for the VIP is that controller's MAC" \
        -- test "$(vip_neighbor_mac)" = "$(node_mac "$HOLDER" 2>/dev/null || true)"
}

# --- etcd --------------------------------------------------------------------------------------------------

# leader_changed OLD_LEADER_ID VICTIM -> a surviving member reports a different leader.
# Sets NEW_LEADER (the ID) and SEEN_FROM (the member that reported it).
leader_changed() {
    local name l
    for name in "${NODE_NAMES[@]}"; do
        [ "$name" != "$2" ] || continue
        l=$(etcd_leader "$name" 2>/dev/null || true)
        if [ -n "$l" ] && [ "$l" != "$1" ]; then NEW_LEADER=$l SEEN_FROM=$name; return 0; fi
    done
    return 1
}

stage_etcd() {
    ensure_namespace
    local victim pid term_before t0 elect hold gap
    etcd_has_quorum
    [ -n "$LEADER_NODE" ] || return
    # The worst case is one controller losing two things at once: the raft leader, and the etcd
    # member that the VIP holder's keepalived advertises. So the VIP holder is made the raft
    # leader first, and then its etcd process is frozen for FREEZE seconds.
    victim=$(vip_holders)
    if [ "$(wc -w <<<"$victim")" -ne 1 ]; then
        check "exactly one controller carries the VIP, so that its etcd can be frozen" -- false
        return
    fi
    if [ "$LEADER_NODE" != "$victim" ]; then
        info "moving the leadership of raft to the VIP holder $victim"
        # etcdctl names a member by its ID in hex; member_id has it in decimal.
        etcdctl_in "$LEADER_NODE" move-leader "$(printf '%x' "$(( $(member_id "$victim") ))")" >/dev/null 2>&1 || true
    fi
    check "the VIP holder $victim leads raft: freezing its etcd loses the leader and the API behind the VIP together" \
        -- within 5 raft_leader_is "$victim"
    # The leader and the term read above are from before the move.
    LEADER_ID=$(member_id "$victim") TERM=$(etcd_term "$victim")
    term_before=$TERM

    # Lose the leader for good: freeze its etcd process (SIGSTOP). A crash is not a loss: the
    # kubelet recreates a dead static pod within a second and the same member gets re-elected.
    # A frozen one is a hung leader, until the kubelet's liveness probe has timed out 8 times:
    # measured on a follower, it was killed and restarted 123 s after the freeze.
    # The two survivors have to elect a leader and commit without it.
    pid=$(etcd_pid "$victim")
    info "freezing the etcd process of $victim (PID $pid) for ${FREEZE} s, probing the API through the VIP every 0.5 s"
    start_watch
    t0=$EPOCHREALTIME
    in_node "$victim" -- kill -STOP "$pid"
    NEW_LEADER='' SEEN_FROM=''
    within 15 leader_changed "$LEADER_ID" "$victim" && elect=$(elapsed "$t0") || elect=99
    NEW_LEADER_NODE=$(leader_name "${NEW_LEADER:-}" 2>/dev/null || true)
    check "the two survivors elect a new leader within 15 s (took ${elect} s: ${NEW_LEADER_NODE:-nobody}, seen from ${SEEN_FROM:-nobody})" \
        -- under "$elect" 15 "the election took"
    check "a write on a surviving controller is committed while the old leader is still down" -- write_on_survivor "quorum-$(date +%s)" "$victim"
    # keepalived only advertises while it sees the API of the VIP holder healthy; the k0s
    # controller (and with it the local etcd the keepalived instance belongs to) is frozen, so
    # the VRRP advertisements stop, the backup's hold timer (3 x advert interval) expires, and
    # a survivor takes the address.
    # For a few seconds the old holder still carries the address beside the new one, so what is
    # waited for is that it has let go of it.
    if within "$VIP_LIMIT" vip_left "$victim"; then
        check "the VIP leaves $victim for $(vip_holders), and the API answers through it, while $victim's etcd is still frozen (after $(elapsed "$t0") s)" -- true
    else
        check "the VIP did not leave $victim within $VIP_LIMIT s of its etcd freezing" -- false
    fi
    until elapsed "$t0" | awk -v f="$FREEZE" '{ exit !($1 >= f) }'; do sleep 0.5; done
    in_node "$victim" -- kill -CONT "$pid"
    hold=$(elapsed "$t0")
    gap=$(vip_gap "$WATCH_LOG" "$t0")
    info "  etcd was frozen for $hold s; the API through the VIP was unreachable for $gap s"
    stop_watch >/dev/null
    check "the API through the VIP was unreachable for less than $VIP_LIMIT s" -- under "$gap" "$VIP_LIMIT" "the API was gone"
    check "the old leader comes back on resume: healthy again, without a restart" -- within 30 etcdctl_in "$victim" endpoint health
    sleep 2
    etcd_has_quorum
    check "the raft term advanced ($term_before -> ${TERM:-?}): the old leader cannot resume with stale authority" \
        -- awk -v o="$term_before" -v n="${TERM:-0}" 'BEGIN { exit !(n > o) }'
    check "the resumed member follows the new leader $NEW_LEADER_NODE (no leadership flap)" -- same_value "${LEADER_ID:-}" "${NEW_LEADER:-}" "${NEW_LEADER:-}"
    # The freeze outlasted keepalived's view of the API and the leases of the scheduler and
    # the controller manager on the victim: each gave up its lease and exited, and the kubelet
    # starts them again. It restarts a container that has crashed before only after 10 s,
    # doubled at every further crash and up to 5 min, so a controller whose lease holders have
    # crashed often needs that long.
    info "waiting for the scheduler and the controller manager on $victim to come back on their own"
    if t=$(within 360 lease_holders_ready "$victim" && elapsed "$t0"); then
        check "they are Running and Ready again, $(awk -v h="$hold" -v t="$t" 'BEGIN { printf "%.0f", t - h }') s after the resume" -- true
    else
        check "the scheduler or the controller manager on $victim is not Ready 360 s after the resume" -- false
    fi
}

# --- ha-vip ------------------------------------------------------------------------------------------------

# vip_moved_from NAME -> another controller carries the VIP and answers.
vip_moved_from() { [ "$(vip_holders)" != "$1" ] && vip_ok; }

stage_ha_vip() {
    ensure_namespace
    local round label fn holder after gap since t stop_s
    for round in "graceful stop:node_stop" "forced stop:node_stop_force"; do
        label=${round%%:*} fn=${round#*:}
        vip_has_one_owner
        [ "$(wc -w <<<"${HOLDER:-}")" -eq 1 ] || break
        holder=$HOLDER
        info "--- $label of the VIP holder $holder, probing the API through the VIP every 0.5 s"
        start_watch
        t=$EPOCHREALTIME
        "$fn" "$holder"
        stop_s=$(elapsed "$t")
        within "$VIP_LIMIT" vip_moved_from "$holder" || true
        after=$(vip_holders)
        # Not `gap=$(stop_watch)`: that runs in a subshell, which cannot clear WATCH_PID for the
        # exit trap.
        stop_watch >/dev/null
        gap=$(vip_gap "$WATCH_LOG")
        if [ "$fn" = node_stop ]; then
            # Beyond its stop timeout systemd has not stopped the controller, only killed what would
            # not stop (the API server: docs/04).
            check "systemd stopped the controller within its stop timeout ($MASTER_STOP_TIMEOUT): stop returned after ${stop_s} s" \
                -- under "$stop_s" "$((STOP_TIMEOUT_S + 15))" "stop took"
        fi
        info "the VIP went from $holder to ${after:-nobody}; the API was unreachable for $gap s"
        check "another controller takes the VIP over" -- test "${after:-}" != "$holder"
        check "within $VIP_LIMIT s (took $gap s)" -- under "$gap" "$VIP_LIMIT" "the takeover took"
        check "the host's ARP entry for the VIP now points at $after" \
            -- test "$(vip_neighbor_mac)" = "$(node_mac "$after" 2>/dev/null || true)"
        check "with two controllers the cluster still commits writes" -- write_through_vip "failover-$(date +%s)"

        info "--- starting $holder again"
        since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        node_start "$holder"
        if t=$(wait_healthy "$holder" 300 "$since"); then
            check "$holder is a full member again ${t} s after the start" -- true
        else
            check "$holder is not healthy 300 s after the start" -- false
        fi
        check "the VIP stays with $after when $holder returns" -- test "$(vip_holders)" = "$after"
    done
}

# --- reboot ------------------------------------------------------------------------------------------------

# shellcheck disable=SC2016  # the shell inside the controller expands the paths
sysctls_applied() { in_node "$1" -- sh -c 'test "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 && test "$(cat /proc/sys/net/bridge/bridge-nf-call-iptables)" = 1'; }
# keepalived runs inside the k0s controller process; the k0s service being active is what
# proves the VRRP instance is up again after a restart.
k0s_service_active() { in_node "$1" -- systemctl is-active --quiet k0scontroller; }

stage_reboot() {
    local name since t0 t gap holder restart_s
    info "probing the API through the VIP every 0.5 s while each controller is restarted in turn"
    start_watch
    for name in "${NODE_NAMES[@]}"; do
        holder=$(vip_holders)
        info "--- restart $name (the VIP is on $holder)"
        t0=$EPOCHREALTIME
        since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        node_restart "$name"
        restart_s=$(elapsed "$t0")
        check "  systemd stopped it within its stop timeout ($MASTER_STOP_TIMEOUT): restart returned after ${restart_s} s" \
            -- under "$restart_s" "$((STOP_TIMEOUT_S + 15))" "restart took"
        if t=$(wait_healthy "$name" 300 "$since" "$t0"); then
            check "$name is a full member again ${t} s after the restart began (restart itself returned after ${restart_s} s)" -- true
        else
            check "$name is not healthy 300 s after the restart" -- false
        fi
        check "  /dev/kmsg is there again (a profile device, not a one-off mknod)" -- in_node "$name" -- test -c /dev/kmsg
        check "  the sysctls are applied again (ip_forward, bridge-nf-call-iptables)" -- sysctls_applied "$name"
        check "  the k0s controller service (with its keepalived instance) is active again" -- k0s_service_active "$name"
        gap=$(vip_gap "$WATCH_LOG" "$t0")
        info "  API through the VIP during this restart (the VIP was on $holder): unreachable for $gap s"
    done
    gap=$(vip_gap "$WATCH_LOG")
    stop_watch >/dev/null
    check "the API through the VIP was never unreachable for $VIP_LIMIT s or more (longest gap $gap s)" -- under "$gap" "$VIP_LIMIT" "longest gap"
    etcd_has_quorum
    vip_has_one_owner
}

# --- post-reboot -------------------------------------------------------------------------------------------

modules_loaded() {
    local m builtin
    builtin="/lib/modules/$(uname -r)/modules.builtin"
    for m in $HOST_MODULES; do
        grep -qw "$m" /proc/modules \
            || grep -qE "/${m}\.ko" "$builtin" 2>/dev/null \
            || { echo "$m is not loaded"; return 1; }
    done
}

stage_post_reboot() {
    local name t since ready=0 want sysctl_file="$ROOT/host/host-sysctl.conf"
    ! is_pve || sysctl_file="$ROOT/host/pve-sysctl.conf"
    info "the host has been up for $(awk '{printf "%d", $1}' /proc/uptime) s"
    check "the kernel modules of host/k8s-modules.conf are loaded again (systemd-modules-load)" -- modules_loaded
    want=$(awk -F ' = ' '$1 == "net.netfilter.nf_conntrack_max" {print $2}' "$sysctl_file")
    check "net.netfilter.nf_conntrack_max is $want again (systemd-sysctl runs after the modules)" -- test "$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)" = "$want"
    check "fs.inotify.max_user_instances >= 8192 again" -- test "$(sysctl -n fs.inotify.max_user_instances)" -ge 8192
    # Every status kubectl can read is from before the reboot, so require this boot's kubelets.
    since=$(date -u -d "-$(cut -d. -f1 /proc/uptime) seconds" +%Y-%m-%dT%H:%M:%SZ)
    for name in "${NODE_NAMES[@]}"; do
        if t=$(wait_healthy "$name" 300 "$since"); then ready=$((ready + 1)); else check "$name is not back 300 s after the boot" -- false; fi
    done
    check "all three controllers came back on their own (onboot=1): full members again, $(awk '{printf "%d", $1}' /proc/uptime) s after the kernel started" -- test "$ready" -eq 3
    etcd_has_quorum
    vip_has_one_owner
}

# --- connectivity -----------------------------------------------------------------------------------------

render_netcheck() { sed "s|@@IMAGE@@|$NETCHECK_IMAGE|" "$ROOT/validate/netcheck.yaml" >"$STATE/validate-netcheck.yaml"; }

apply_netcheck() {
    local name
    for name in "${NODE_NAMES[@]}"; do
        running "$name" || continue
        push_file "$name" "$STATE/validate-netcheck.yaml" /etc/lxc-k0s/validate-netcheck.yaml
        if in_node "$name" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf --request-timeout=20s apply -f /etc/lxc-k0s/validate-netcheck.yaml; then
            return 0
        fi
    done
    return 1
}

netcheck_ready() {
    local status desired ready
    status=$(kctl -n "$NS" get daemonset netcheck -o 'jsonpath={.status.desiredNumberScheduled}/{.status.numberReady}' 2>/dev/null)
    desired=${status%/*}; ready=${status#*/}
    [[ $desired =~ ^[1-9][0-9]*$ ]] && [ "$ready" = "$desired" ]
}

# pod_gets CLIENT TARGET ADDRESS EXPECTED_BODY -> wget inside CLIENT returns the expected body.
pod_gets() {
    local body
    body=$(kctl -n "$NS" exec "$1" -- wget -qO- -T 3 "http://$2:8080/" 2>/dev/null || true)
    [ "$body" = "$3" ] || { echo "got '${body:-nothing}', expected '$3'"; return 1; }
}

# clusterip_reaches_all CLIENT CLUSTERIP -> 30 requests to the Service answer from all three pods.
clusterip_reaches_all() {
    local out
    # shellcheck disable=SC2016  # the shell inside the pod expands $1 and $i
    out=$(kctl -n "$NS" exec "$1" -- sh -c 'i=0; while [ $i -lt 30 ]; do wget -qO- -T 3 "http://$1/" || echo failed; i=$((i + 1)); done' _ "$2" 2>/dev/null \
        | sed 's/\r$//' | sort -u || true)
    [ "$(printf '%s\n' "$out" | grep -c '^served-by ')" -eq "${#P_NAME[@]}" ] || { echo "responders: $(printf '%s' "$out" | tr '\n' ' ')"; return 1; }
}

# resolves CLIENT NAME IP -> NAME resolves to IP inside CLIENT.
resolves() {
    local out
    out=$(kctl -n "$NS" exec "$1" -- nslookup "$2" 2>/dev/null || true)
    grep -q "^Address: $3\$" <<<"$out" || { echo "$2 does not resolve to $3"; return 1; }
}

# single_iptables_backend NAME -> kube-proxy's and Calico's rules exist, and only in iptables-nft.
single_iptables_backend() {
    local legacy
    legacy=$(in_node "$1" -- iptables-legacy-save 2>/dev/null | grep -c '^-A' || true)
    [ "$legacy" = 0 ] || { echo "$legacy rules in the legacy xtables tables"; return 1; }
    [ "$(in_node "$1" -- iptables-nft-save 2>/dev/null | grep -Ec '^-A (KUBE|cali)')" -gt 0 ] || { echo "no kube-proxy/Calico rule in the nf_tables backend"; return 1; }
}

stage_connectivity() {
    local i j cip pods expected
    ensure_namespace
    info "starting one test pod per Kubernetes node (DaemonSet netcheck in namespace $NS)"
    render_netcheck
    apply_netcheck >/dev/null
    check "test pods, one per node, Running and Ready" -- within 240 netcheck_ready

    P_NAME=() P_NODE=() P_IP=()
    pods=$(kctl -n "$NS" get pods -l k8s-app=netcheck -o 'jsonpath={range .items[*]}{.metadata.name} {.spec.nodeName} {.status.podIP}{"\n"}{end}')
    while read -r name node ip; do P_NAME+=("$name"); P_NODE+=("$node"); P_IP+=("$ip"); done <<<"$pods"
    for i in "${!P_NAME[@]}"; do
        for j in "${!P_NAME[@]}"; do
            [ "$i" != "$j" ] || continue
            check "pod to pod, ${P_NODE[i]} -> ${P_NODE[j]}: ${P_NAME[i]} gets the page of ${P_NAME[j]}" \
                -- pod_gets "${P_NAME[i]}" "${P_IP[j]}" "served-by ${P_NAME[j]}"
        done
    done

    cip=$(kctl -n "$NS" get service netcheck -o 'jsonpath={.spec.clusterIP}')
    info "Service netcheck has ClusterIP $cip"
    check "ClusterIP: 30 requests from one pod are spread over all test pods" -- clusterip_reaches_all "${P_NAME[0]}" "$cip"
    check "ClusterIP by name inside the namespace (http://netcheck/)" -- pod_gets_service_name "${P_NAME[0]}"
    expected=$(int_to_ipv4 $(( $(ipv4_to_int "${SERVICE_CIDR%/*}") + 1 )))
    check "DNS: kubernetes.default.svc.cluster.local resolves to $expected" -- resolves "${P_NAME[0]}" kubernetes.default.svc.cluster.local. "$expected"
    check "DNS: netcheck.$NS.svc.cluster.local resolves to the ClusterIP" -- resolves "${P_NAME[0]}" "netcheck.$NS.svc.cluster.local." "$cip"
    check "DNS: the short name netcheck resolves through the search path" -- resolves "${P_NAME[0]}" netcheck "$cip"
    check "DNS: a name that does not exist is answered with a failure" \
        -- kctl_not "$NS" "${P_NAME[0]}" no-such-service.lxc-k0s-validate.svc.cluster.local.
    for i in "${!P_NAME[@]}"; do
        check "on ${P_NODE[i]}, kube-proxy and Calico rules exist and live only in the nf_tables backend" -- single_iptables_backend "${P_NODE[i]}"
    done
}

# pod_gets_service_name CLIENT -> the Service answers by its name; any of the pods may serve.
pod_gets_service_name() {
    local body
    body=$(kctl -n "$NS" exec "$1" -- wget -qO- -T 3 http://netcheck/ 2>/dev/null | sed 's/\r$//' || true)
    [[ $body == "served-by "* && " ${P_NAME[*]} " == *" ${body#served-by } "* ]] || { echo "got '${body:-nothing}'"; return 1; }
}

# kctl_not NAMESPACE POD ARG... -> nslookup inside POD fails.
kctl_not() { ! kctl -n "$1" exec "$2" -- nslookup "$3" >/dev/null 2>&1; }

# --- main --------------------------------------------------------------------------------------------------

for stage in "${stages[@]}"; do
    case $stage in
        etcd) run_stage etcd stage_etcd ;;
        ha-vip) run_stage ha-vip stage_ha_vip ;;
        reboot) run_stage reboot stage_reboot ;;
        post-reboot) run_stage post-reboot stage_post_reboot ;;
        connectivity) run_stage connectivity stage_connectivity ;;
        *) die "unknown validation stage '$stage' (etcd | ha-vip | reboot | post-reboot | connectivity)" ;;
    esac
done

echo
if [ "$FAILED" -eq 0 ]; then
    ok "validation passed"
else
    warn "validation FAILED: at least one check above did not pass"
    exit 1
fi
