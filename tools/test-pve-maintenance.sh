#!/usr/bin/env bash
# Exercise planned HA maintenance without a PVE cluster or any migration side effects.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lab=$(mktemp -d "${TMPDIR:-/tmp}/lxc-k0s-maintenance-test.XXXXXXXX")
trap 'rm -rf "$lab"' EXIT

cat >"$lab/cluster.env" <<'ENVEOF'
LXC="pve"
BRIDGE="vmbr0"
BRIDGE_CIDR="192.168.99.1/24"
BRIDGE_DHCP_RANGE="192.168.99.100-192.168.99.250"
STORAGE_POOL="rbd-cinder"
STORAGE_DRIVER="rbd"
STORAGE_SOURCE=""
STORAGE_SIZE="24GiB"
IMAGE="cephfs-glance:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
VIP="192.168.99.20"
NODE_INTERFACE="eth0"
MASTERS=("kcp1=192.168.99.17" "kcp2=192.168.99.18" "kcp3=192.168.99.19")
PVE_HOSTS=("local" "192.168.99.32" "192.168.99.35")
PVE_EXTRA_HOSTS=("192.168.99.33" "192.168.99.36")
PVE_CTIDS=("301" "302" "303")
PVE_HA_EXTRA_CTIDS=("123")
PVE_UNPRIVILEGED="1"
PVE_DISK_SIZE="24"
PVE_GATEWAY="192.168.99.1"
PVE_NAMESERVER="192.168.99.1"
MASTER_CPU="2"
MASTER_MEMORY="4GiB"
MASTER_STOP_TIMEOUT="20s"
ETCD_FSYNC_MAX_MS="150"
K0S_VERSION="v1.37.4+k0s.0"
K0S_SHA256="db366ea4f8b0a36e1e55f64d76e5a42f2f33ac4c4e419e9811060ea420121cb4"
K0S_VRRP_PASS="lxck0s"
K0S_VRRP_ID="51"
NETCHECK_IMAGE="docker.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
POD_CIDR="10.244.0.0/16"
SERVICE_CIDR="10.96.0.0/16"
DNS_DOMAIN="cluster.local"
IGNORE_PREFLIGHT_ERRORS=""
WORKERS=("kwk1=192.168.99.15" "kwk2=192.168.99.16")
PVE_WORKER_HOSTS=("192.168.99.35" "192.168.99.32")
PVE_WORKER_CTIDS=("311" "312")
WORKER_CPU="4"
WORKER_MEMORY="8GiB"
PVE_WORKER_DISK_GB="200"
ENVEOF

# create-workers.sh normally derives these names from WORKERS.
WORKER_NAMES=(kwk1 kwk2)
export LXC_K0S_ENV="$lab/cluster.env"
. "$REPO/host/pve-maintenance.sh"
STATE="$lab/state"
HA_FILE="$lab/ha-status"
cat >"$HA_FILE" <<'HAEOF'
service ct:123 (rack05, started)
service ct:301 (rack01, started)
service ct:302 (rack02, started)
service ct:303 (rack05, started)
service ct:311 (rack05, started)
service ct:312 (rack02, started)
HAEOF

ha_status() { cat "$HA_FILE"; }
host_name() {
    case "$1" in
        local|192.168.99.31|rack01) echo rack01 ;;
        192.168.99.32|rack02) echo rack02 ;;
        192.168.99.33|rack03) echo rack03 ;;
        192.168.99.35|rack05) echo rack05 ;;
        192.168.99.36|rack06) echo rack06 ;;
        *) return 1 ;;
    esac
}
source_host() { echo rack05; }
LOW_MEMORY=0
host_run() {
    # OpenSSH inherits and may consume the caller's stdin unless -n is used.
    cat >/dev/null
    local host=$1
    shift
    # shellcheck disable=SC2016
    case "$*" in
        'pct list')
            [ "$host" = rack05 ] && printf 'VMID Status Lock Name\n123 running bastion-ha\n303 running kcp3\n311 running kwk1\n320 running obsidian-livesync\n'
            ;;
        'pct config 123') echo 'memory: 12288' ;;
        'pct config 301'|'pct config 302'|'pct config 303') echo 'memory: 6144' ;;
        'pct config 311'|'pct config 312') echo 'memory: 32768' ;;
        'awk /MemAvailable:/ {print int($2 / 1024)} /proc/meminfo')
            if [ "$LOW_MEMORY" = 1 ]; then echo 1024; else echo 131072; fi
            ;;
        *) return 1 ;;
    esac
}

build_drain_plan rack05
[ "${PLAN_SIDS[*]}" = 'ct:123 ct:303 ct:311' ]
[ "${PLAN_TARGETS[*]}" = 'rack01 rack03 rack02' ]
[ "$(source_unmanaged_ctids rack05)" = 320 ]

ready_sample=$'monitoring grafana 1/1 Running 0 1h\nbatch job 0/1 Completed 0 1h'
[ -z "$(print_unready_pods <<<"$ready_sample")" ]
[ "$(print_unready_pods <<<'monitoring grafana 0/1 Running 0 1h')" = 'monitoring grafana 0/1 Running 0 1h' ]
[ "$(print_unready_pods <<<'monitoring grafana 1/1 Pending 0 1h')" = 'monitoring grafana 1/1 Pending 0 1h' ]

PLAN_SIDS=(); PLAN_SOURCES=(); PLAN_TARGETS=(); PLANNED_MIB=()
LOW_MEMORY=1
if (build_drain_plan rack05 >/dev/null 2>&1); then
    echo 'capacity failure did not stop planning' >&2
    exit 1
fi
LOW_MEMORY=0

mkdir -p "$STATE"
cat >"$STATE/drain.tsv" <<'STATEEOF'
# action=drain
# source=rack05
ct:123	rack05	rack01
ct:303	rack05	rack03
ct:311	rack05	rack02
STATEEOF
printf '%s\n' "$STATE/drain.tsv" >"$STATE/ha-maintenance-last"
cat >"$HA_FILE" <<'HAEOF'
service ct:123 (rack01, started)
service ct:301 (rack01, started)
service ct:302 (rack02, started)
service ct:303 (rack03, started)
service ct:311 (rack02, started)
service ct:312 (rack02, started)
HAEOF
PLAN_SIDS=(); PLAN_SOURCES=(); PLAN_TARGETS=(); PLANNED_MIB=()
build_restore_plan rack05
[ "${PLAN_SIDS[*]}" = 'ct:311 ct:303 ct:123' ]
[ "${PLAN_TARGETS[*]}" = 'rack05 rack05 rack05' ]

sed -i.bak 's/service ct:311 (rack02, started)/service ct:311 (rack03, started)/' "$HA_FILE"
PLAN_SIDS=(); PLAN_SOURCES=(); PLAN_TARGETS=(); PLANNED_MIB=()
if (build_restore_plan rack05 >/dev/null 2>&1); then
    echo 'restore accepted an unexpected current placement' >&2
    exit 1
fi

echo 'pve maintenance dry-run and restore tests passed'
