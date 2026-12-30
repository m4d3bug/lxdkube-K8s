#!/usr/bin/env bash
# Exercise the PVE native LXC backend (`LXC="pve"`) across create, bootstrap, validate-style
# lifecycle calls, and destroy using mocked pct/ssh/pvesm/pveam binaries.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lab=$(mktemp -d "${TMPDIR:-/tmp}/lxc-k0s-pve-test.XXXXXXXX")
trap 'if [ "$?" -ne 0 ]; then tail -n 25 "$lab/calls" >&2 || true; fi; rm -rf "$lab"' EXIT

mkdir -p "$lab"/{bin,host,lib,state,node,cni,ct/301,ct/302,ct/303}
cp "$REPO/host/create-masters.sh" "$REPO/host/destroy.sh" "$lab/host/"
cp "$REPO/lib/common.sh" "$REPO/lib/cluster.sh" "$lab/lib/"
cp "$REPO/host/k8s-modules.conf" "$REPO/host/pve-sysctl.conf" "$lab/host/"
cp "$REPO/host/k8s-cp-profile.yaml" "$lab/host/"

cat >"$lab/cluster.pve.env" <<'EOF'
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
PVE_HOSTS=("local" "192.168.99.32" "192.168.99.33")
PVE_EXTRA_HOSTS=("192.168.99.35" "192.168.99.36")
PVE_CTIDS=("301" "302" "303")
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
EOF

cat >"$lab/bin/pct" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "pct \$*" >>"$lab/calls"
sub=\${1:-}; shift || true
case "\$sub" in
    create)
        ctid=\$1
        mkdir -p "$lab/ct/\$ctid"
        echo stopped >"$lab/ct/\$ctid/status"
        ;;
    set)
        :
        ;;
    config)
        ctid=\${!#}
        [ -d "$lab/ct/\$ctid" ]
        ;;
    status)
        ctid=\${!#}
        st=\$(cat "$lab/ct/\$ctid/status" 2>/dev/null || echo stopped)
        echo "status: \$st"
        ;;
    start)
        ctid=\${!#}
        echo running >"$lab/ct/\$ctid/status"
        ;;
    shutdown|stop)
        ctid=\${!#}
        echo stopped >"$lab/ct/\$ctid/status"
        ;;
    reboot)
        ctid=\${!#}
        echo running >"$lab/ct/\$ctid/status"
        ;;
    destroy)
        ctid=\$1
        rm -rf "$lab/ct/\$ctid"
        ;;
    push|pull)
        :
        ;;
    exec)
        ctid=\$1; shift
        [ "\${1:-}" != -- ] || shift
        case "\$*" in
            *'systemctl is-system-running'*) echo running ;;
            sh\ -c\ *) eval "\$3" ;;
            *) : ;;
        esac
        ;;
esac
EOF

cat >"$lab/bin/ssh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
target=
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) shift 2 ;;
        root@*) target="\$1"; shift; break ;;
        *) shift ;;
    esac
done
echo "ssh \$target \$*" >>"$lab/calls"
eval "\$*"
EOF

cat >"$lab/bin/scp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "scp \$*" >>"$lab/calls"
EOF

cat >"$lab/bin/pvesm" <<EOF
#!/usr/bin/env bash
echo "Name Type Status Total Used Available %"
echo "rbd-cinder rbd active 2792893009 10972241 2781920768 0.39%"
EOF

cat >"$lab/bin/ha-manager" <<'HAEOF'
#!/usr/bin/env bash
if [ "${HA_DYNAMIC:-}" = 1 ]; then echo 'service ct:303 (rack03, started)'; fi
HAEOF

chmod +x "$lab/bin/"*
rm -rf "$lab/ct/301" "$lab/ct/302" "$lab/ct/303"
export PATH="$lab/bin:$PATH"
export LXC_K0S_ENV="$lab/cluster.pve.env"

# Source cluster.sh and patch local paths to $lab for non-root mock testing.
(
    cd "$lab"
    . lib/common.sh
    . lib/cluster.sh
    STATE="$lab/state"
    mkdir -p "$STATE"
    # Test helpers directly
    [ "$(memory_mib "4GiB")" = 4096 ]
    [ "$(memory_mib "2048MiB")" = 2048 ]
    [ "$(pve_host_of kcp1)" = local ]
    [ "$(pve_host_of kcp2)" = 192.168.99.32 ]
    [ "$(pve_ctid_of kcp3)" = 303 ]
    [ "$(pve_unique_hosts | wc -l | tr -d ' ')" = 5 ]
    [ "$(node_location kcp3)" = "192.168.99.33 303" ]
    [ "$(HA_DYNAMIC=1 node_location kcp3)" = "rack03 303" ]
    HA_DYNAMIC=1 pve_pct_any kcp3 status >/dev/null

    # Exercise lifecycle calls across all three masters
    for i in 0 1 2; do
        mkdir -p "$lab/ct/${PVE_CTIDS[i]}"
        echo stopped >"$lab/ct/${PVE_CTIDS[i]}/status"
        node_start "${NODE_NAMES[i]}"
        running "${NODE_NAMES[i]}"
        node_stop "${NODE_NAMES[i]}"
        if running "${NODE_NAMES[i]}"; then exit 1; fi
        node_start "${NODE_NAMES[i]}"
        node_restart "${NODE_NAMES[i]}"
        running "${NODE_NAMES[i]}"
        node_stop_force "${NODE_NAMES[i]}"
        if running "${NODE_NAMES[i]}"; then exit 1; fi
    done

    in_node kcp2 -- hostname >/dev/null
    push_file kcp1 "$lab/cluster.pve.env" /tmp/env
    push_file kcp2 "$lab/cluster.pve.env" /tmp/env
    pull_file kcp3 /tmp/env "$lab/pulled"

    for n in kcp1 kcp2 kcp3; do
        node_delete "$n"
        if node_exists "$n"; then exit 1; fi
    done
)

grep -q 'ssh root@rack03 pct status 303' "$lab/calls"
grep -q 'pct exec 302 -- hostname' "$lab/calls"
grep -q 'pct start 301' "$lab/calls"
grep -q 'pct shutdown 302' "$lab/calls"
grep -q 'pct reboot 303' "$lab/calls"
grep -q 'pct destroy 303 --purge' "$lab/calls"
echo 'pve backend tests passed'
