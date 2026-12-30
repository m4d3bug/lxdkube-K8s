#!/usr/bin/env bash
# lxc-k0s drain-host/restore-host -- planned PVE HA maintenance with verification.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh

# create-workers.sh derives these for its own run; maintenance starts from the environment.
if [ "${WORKER_NAMES+x}" != x ] && [ "${WORKERS+x}" = x ]; then
    WORKER_NAMES=()
    for pair in "${WORKERS[@]}"; do WORKER_NAMES+=("${pair%%=*}"); done
fi

ACTION=${1:-}
SOURCE_ARG=${2:-}
EXECUTE=0
[ "${3:-}" != --yes ] || EXECUTE=1
[ "${3:-}" != --dry-run ] || EXECUTE=0
[ -z "${4:-}" ] || die "usage: lxc-k0s drain-host|restore-host HOST [--dry-run|--yes]"

PLAN_SIDS=()
PLAN_SOURCES=()
PLAN_TARGETS=()
declare -A HOST_NAMES=()
declare -A PLANNED_MIB=()
CHECK_NODE=
STATE_FILE=

ha_status() { ha-manager status; }

host_name() {
    local host=$1
    if [ -z "${HOST_NAMES[$host]+x}" ]; then
        if [ "$host" = local ]; then HOST_NAMES[$host]=$(hostname); else HOST_NAMES[$host]=$(host_run "$host" hostname); fi
    fi
    printf '%s\n' "${HOST_NAMES[$host]}"
}

source_host() {
    if [ "$SOURCE_ARG" = local ]; then hostname; else host_name "$SOURCE_ARG"; fi
}

current_node() {
    local sid=$1
    ha_status | awk -v sid="$sid" '$1 == "service" && $2 == sid { gsub(/[(),]/, "", $3); print $3; exit }'
}

controller_ctid() { printf 'ct:%s\n' "${PVE_CTIDS[$1]}"; }
worker_ctid() { printf 'ct:%s\n' "${PVE_WORKER_CTIDS[$1]}"; }

managed_ctids() {
    local ctid
    if [ "${PVE_HA_EXTRA_CTIDS+x}" = x ]; then
        for ctid in "${PVE_HA_EXTRA_CTIDS[@]}"; do printf '%s\n' "$ctid"; done
    fi
    printf '%s\n' "${PVE_CTIDS[@]}"
    if [ "${PVE_WORKER_CTIDS+x}" = x ]; then printf '%s\n' "${PVE_WORKER_CTIDS[@]}"; fi
}

source_unmanaged_ctids() {
    local source=$1 managed=' ' ids='' ctid
    while read -r ctid; do managed+="$ctid "; done < <(managed_ctids)
    while read -r ctid _; do
        [[ $ctid =~ ^[0-9]+$ ]] || continue
        case "$managed" in *" $ctid "*) ;; *) ids+="${ids:+,}$ctid" ;; esac
    done < <(host_run "$source" pct list)
    printf '%s\n' "$ids"
}

stable_controller() {
    local i name host
    for i in "${!NODE_NAMES[@]}"; do
        name=${NODE_NAMES[i]}
        host=$(host_name "$(pve_host_of "$name")")
        [ "$host" = "$(source_host)" ] && continue
        running "$name" || continue
        CHECK_NODE=$name
        return 0
    done
    die "no controller outside $(source_host) can validate the maintenance"
}

api_ready() {
    [ "$(in_node "$CHECK_NODE" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf \
        --server "https://$VIP:6443" --request-timeout=5s get --raw=/readyz 2>/dev/null)" = ok ]
}

etcd_members_ready() {
    local out name
    out=$(in_node "$CHECK_NODE" -- k0s etcd member-list 2>/dev/null) || return 1
    for name in "${NODE_NAMES[@]}"; do
        grep -q "\"$name\":" <<<"$out" || return 1
    done
}

print_unready_pods() {
    awk '$4 != "Completed" { split($3, ready, "/"); if ($4 != "Running" || ready[1] != ready[2]) print }'
}

pods_ready() {
    local bad
    bad=$(in_node "$CHECK_NODE" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf \
        --server "https://$VIP:6443" --request-timeout=10s get pods -A --no-headers 2>/dev/null \
        | print_unready_pods)
    [ -z "$bad" ] || { printf '%s\n' "$bad" >&2; return 1; }
}

check_capacity() {
    local sid=$1 source=$2 target=$3 ctid=${1#ct:} mib avail
    mib=$(host_run "$source" pct config "$ctid" | awk '/^memory:/ {print $2}')
    [[ $mib =~ ^[0-9]+$ ]] || die "cannot read memory for $sid on $source"
    # The awk program is intentionally single-quoted for the remote host.
    # shellcheck disable=SC2016
    avail=$(host_run "$target" awk '/MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
    [[ $avail =~ ^[0-9]+$ ]] || die "cannot read available memory on $target"
    PLANNED_MIB[$target]=$((${PLANNED_MIB[$target]:-0} + mib))
    [ "$avail" -ge $((${PLANNED_MIB[$target]} + 1024)) ] \
        || die "$target has ${avail} MiB available; planned ${PLANNED_MIB[$target]} MiB plus 1024 MiB reserve does not fit"
}

add_plan() {
    local sid=$1 source=$2 target=$3
    [ -n "$target" ] || die "no HA-compatible target with capacity for $sid"
    check_capacity "$sid" "$source" "$target"
    PLAN_SIDS+=("$sid")
    PLAN_SOURCES+=("$source")
    PLAN_TARGETS+=("$target")
}

first_target() {
    local source=$1 h name
    shift
    for h in "$@"; do
        name=$(host_name "$h")
        [ "$name" = "$source" ] && continue
        printf '%s\n' "$name"
        return 0
    done
    return 1
}

build_drain_plan() {
    local source=$1 ctid sid current target i h name occupied
    local prepared=()
    mapfile -t prepared < <(pve_unique_hosts)
    if [ "${PVE_HA_EXTRA_CTIDS+x}" = x ]; then
        for ctid in "${PVE_HA_EXTRA_CTIDS[@]}"; do
            sid="ct:$ctid"
            current=$(current_node "$sid")
            [ "$current" = "$source" ] || continue
            target=$(first_target "$source" "${prepared[@]}") || true
            add_plan "$sid" "$source" "$target"
        done
    fi
    for i in "${!PVE_CTIDS[@]}"; do
        sid="ct:${PVE_CTIDS[i]}"
        current=$(current_node "$sid")
        [ "$current" = "$source" ] || continue
        occupied=' '
        for ctid in "${PVE_CTIDS[@]}"; do
            [ "$ctid" = "${PVE_CTIDS[i]}" ] && continue
            name=$(current_node "ct:$ctid")
            [ -z "$name" ] || occupied+="$name "
        done
        target=
        for h in "${prepared[@]}"; do
            name=$(host_name "$h")
            [ "$name" = "$source" ] && continue
            case "$occupied" in *" $name "*) ;; *) target=$name; break ;; esac
        done
        add_plan "$sid" "$source" "$target"
    done
    if [ "${PVE_WORKER_CTIDS+x}" = x ]; then
        for i in "${!PVE_WORKER_CTIDS[@]}"; do
            sid="ct:${PVE_WORKER_CTIDS[i]}"
            current=$(current_node "$sid")
            [ "$current" = "$source" ] || continue
            target=$(first_target "$source" "${PVE_WORKER_HOSTS[@]}") || true
            add_plan "$sid" "$source" "$target"
        done
    fi
}

build_restore_plan() {
    local source=$1 line sid from target current
    local records=()
    [ -f "$STATE/ha-maintenance-last" ] || die "no recorded drain; restore is unavailable"
    STATE_FILE=$(cat "$STATE/ha-maintenance-last")
    [ -f "$STATE_FILE" ] || die "recorded drain state is missing: $STATE_FILE"
    grep -q "^# source=$source\$" "$STATE_FILE" || die "last drain was not for $source ($STATE_FILE)"
    mapfile -t records < <(tac "$STATE_FILE")
    for line in "${records[@]}"; do
        case "$line" in \#*|'') continue ;; esac
        IFS=$'\t' read -r sid from target <<<"$line"
        current=$(current_node "$sid")
        [ "$current" = "$target" ] || die "$sid is on ${current:-unknown}, expected recorded target $target"
        add_plan "$sid" "$target" "$from"
    done
}

print_plan() {
    local i
    [ "${#PLAN_SIDS[@]}" -gt 0 ] || { ok "no managed HA resources to move"; return 0; }
    for i in "${!PLAN_SIDS[@]}"; do
        info "plan: ${PLAN_SIDS[i]} ${PLAN_SOURCES[i]} -> ${PLAN_TARGETS[i]}"
    done
}

resource_started_on() {
    [ "$(ha_status | awk -v sid="$1" '$1 == "service" && $2 == sid { gsub(/[(),]/, ""); print $3, $4 }')" = "$2 started" ]
}

wait_resource() {
    local sid=$1 target=$2
    wait_for 300 "$sid started on $target" resource_started_on "$sid" "$target"
}

worker_node_ready() {
    [ "$(in_node "$CHECK_NODE" -- k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf \
        --server "https://$VIP:6443" --request-timeout=5s get node "$1" \
        -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]
}

verify_move() {
    local sid=$1 target=$2 ctid=${1#ct:} name i ip
    host_run "$target" pct exec "$ctid" -- true
    case " ${PVE_HA_EXTRA_CTIDS[*]:-} " in
        *" $ctid "*)
            wait_for 120 "$sid nginx and HTTP listener ready" host_run "$target" pct exec "$ctid" -- \
                sh -c 'systemctl is-active nginx >/dev/null && ss -lnt | grep -q ":80 "'
            ip=$(host_run "$target" pct exec "$ctid" -- hostname -I | awk '{print $1}')
            wait_for 60 "$sid HTTP answers from the maintenance host" curl -sS --max-time 5 -o /dev/null "http://$ip/"
            ;;
    esac
    for i in "${!PVE_CTIDS[@]}"; do
        [ "$sid" = "ct:${PVE_CTIDS[i]}" ] || continue
        wait_for 180 "$sid k0s controller active" host_run "$target" pct exec "$ctid" -- systemctl is-active k0scontroller
        wait_for 180 "API and all etcd members after $sid moved" api_ready
        etcd_members_ready || die "etcd member list is incomplete after $sid moved"
    done
    if [ "${WORKER_NAMES+x}" = x ]; then
        for i in "${!WORKER_NAMES[@]}"; do
            [ "$sid" = "ct:${PVE_WORKER_CTIDS[i]}" ] || continue
            name=${WORKER_NAMES[i]}
            wait_for 300 "$name Ready after $sid moved" worker_node_ready "$name"
        done
    fi
    wait_for 180 "API ready after $sid moved" api_ready
}

execute_plan() {
    local i sid source target
    [ "${#PLAN_SIDS[@]}" -gt 0 ] || return 0
    "$ROOT/host/pve-ha.sh"
    stable_controller
    api_ready || die "API is not ready before maintenance"
    etcd_members_ready || die "etcd does not list all three members before maintenance"
    if command -v ceph >/dev/null 2>&1; then
        [ "$(ceph health 2>/dev/null)" = HEALTH_OK ] || die "Ceph is not HEALTH_OK before maintenance"
    fi
    STATE_FILE="$STATE/ha-maintenance-$(date +%Y%m%d-%H%M%S)-$$.tsv"
    printf '# action=%s\n# source=%s\n' "$ACTION" "$(source_host)" >"$STATE_FILE"
    chmod 0600 "$STATE_FILE"
    printf '%s\n' "$STATE_FILE" >"$STATE/ha-maintenance-last"
    chmod 0600 "$STATE/ha-maintenance-last"
    for i in "${!PLAN_SIDS[@]}"; do
        sid=${PLAN_SIDS[i]}; source=${PLAN_SOURCES[i]}; target=${PLAN_TARGETS[i]}
        info "moving $sid from $source to $target"
        ha-manager migrate "$sid" "$target"
        wait_resource "$sid" "$target"
        verify_move "$sid" "$target"
        printf '%s\t%s\t%s\n' "$sid" "$source" "$target" >>"$STATE_FILE"
        ok "$sid verified on $target"
    done
    if [ "$ACTION" = drain ]; then
        wait_for 300 "all workload pods ready after drain" pods_ready
    fi
    ok "maintenance state recorded in $STATE_FILE"
}

main() {
    local source leftovers
    [ "$ACTION" = drain ] || [ "$ACTION" = restore ] || die "usage: lxc-k0s drain-host|restore-host HOST [--dry-run|--yes]"
    [ -n "$SOURCE_ARG" ] || die "usage: lxc-k0s drain-host|restore-host HOST [--dry-run|--yes]"
    require_root
    is_pve || die "host maintenance requires LXC=\"pve\""
    require_pve
    mkdir -p "$STATE"
    source=$(source_host)
    if [ "$ACTION" = drain ]; then build_drain_plan "$source"; else build_restore_plan "$source"; fi
    print_plan
    leftovers=$(source_unmanaged_ctids "$source")
    [ -z "$leftovers" ] || warn "containers outside repository HA maintenance remain on $source: $leftovers"
    if [ "$EXECUTE" -eq 0 ]; then
        info "dry-run only; pass --yes to migrate and verify"
        return 0
    fi
    execute_plan
    "$ROOT/host/pve-ha.sh"
    ok "$ACTION maintenance completed for $source; unmanaged workloads were not moved"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
