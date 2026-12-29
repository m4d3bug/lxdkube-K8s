#!/usr/bin/env bash
# lxc-k0s create-workers -- create the worker CTs (PVE) and join them to the k0s cluster.
# WORKERS=("name=ipv4" ...), parallel to PVE_WORKER_HOSTS / PVE_WORKER_CTIDS.
# A worker CT is created like a controller (unprivileged, nesting/keyctl, /dev/kmsg,
# synced kernel config, swap=0) and joined with a worker token; each gets a data disk
# (PVE_WORKER_DISK_GB on STORAGE_POOL) mounted at /opt/local-path-provisioner for the
# local-path provisioner's dynamic PVCs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus
mkdir -p "$STATE"
chmod 0700 "$STATE"

KC=(k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf)

# WORKER_NAMES / WORKER_IPS feed the node routing helpers in lib/cluster.sh
# (in_node, push_file, pve_pct_any): the arrays are declared before any call.
WORKER_NAMES=()
WORKER_IPS=()

worker_api_up() {
    [ "$(in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" --request-timeout=5s \
        get --raw=/readyz 2>/dev/null)" = ok ]
}
worker_api_up || die "the API does not answer through the VIP: run 'lxc-k0s bootstrap' first"

[ "${#WORKERS[@]}" -eq "${#PVE_WORKER_HOSTS[@]}" ] || die "WORKERS and PVE_WORKER_HOSTS must list the same count"
[ "${#WORKERS[@]}" -eq "${#PVE_WORKER_CTIDS[@]}" ] || die "WORKERS and PVE_WORKER_CTIDS must list the same count"
: "${WORKER_CPU:?}" "${WORKER_MEMORY:?}" "${PVE_WORKER_DISK_GB:?}"

WORKER_NAMES=()
WORKER_IPS=()
for pair in "${WORKERS[@]}"; do
    if [[ ! $pair =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?)=([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
        die "WORKERS entries must look like name=ipv4, got '$pair'"
    fi
    WORKER_NAMES+=("${BASH_REMATCH[1]}")
    WORKER_IPS+=("${BASH_REMATCH[3]}")
done
cidr_bits=${BRIDGE_CIDR#*/}

for i in "${!WORKER_NAMES[@]}"; do
    name=${WORKER_NAMES[i]} ip=${WORKER_IPS[i]}
    host=${PVE_WORKER_HOSTS[i]} ctid=${PVE_WORKER_CTIDS[i]}
    conf="/etc/pve/lxc/${ctid}.conf"
    if node_exists "$name"; then
        info "$name (CT $ctid on $host) already exists"
    else
        info "creating worker $name (CT $ctid on $host) at $ip"
        host_run "$host" pct create "$ctid" "$IMAGE" \
            --hostname "$name" --cores "$WORKER_CPU" --memory "$(memory_mib "$WORKER_MEMORY")" --swap 0 \
            --rootfs "${STORAGE_POOL}:${PVE_DISK_SIZE}" \
            --mp1 "${STORAGE_POOL}:${PVE_WORKER_DISK_GB},mp=/opt/local-path-provisioner" \
            --unprivileged "$PVE_UNPRIVILEGED" \
            --features "nesting=1,keyctl=1" --onboot 1 \
            --nameserver "$PVE_NAMESERVER" \
            --net0 "name=${NODE_INTERFACE},bridge=${BRIDGE},gw=${PVE_GATEWAY},ip=${ip}/${cidr_bits},type=veth" >/dev/null
        host_run "$host" sh -c "
            grep -qxF 'lxc.cgroup2.devices.allow: c 1:11 rwm' '$conf' || printf '%s\n' 'lxc.cgroup2.devices.allow: c 1:11 rwm' >> '$conf'
            grep -qxF 'lxc.mount.entry: /dev/kmsg dev/kmsg none bind,optional,create=file' '$conf' || printf '%s\n' 'lxc.mount.entry: /dev/kmsg dev/kmsg none bind,optional,create=file' >> '$conf'
        "
    fi
    running "$name" || node_start "$name"

    booted() { [[ $(in_node "$name" -- systemctl is-system-running 2>/dev/null) =~ ^(running|degraded)$ ]]; }
    wait_for 180 "$name booted" booted

    # sync_kernel_config resolves the host/CTID through the controller arrays; do the
    # worker's copy inline through the worker arrays.
    if is_pve; then
        host_run "$host" sh -c 'k="config-$(uname -r)"; pct push "$1" "/boot/$k" "/boot/$k" >/dev/null && pct exec "$1" -- chmod 0444 "/boot/$k"' _ "$ctid"
    fi

    # The node/ scripts read /etc/lxc-k0s/node.env; workers get their own with the same
    # k0s pins the controllers carry.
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
    in_node "$name" -- mkdir -p /etc/lxc-k0s /opt/lxc-k0s
    push_file "$name" "$STATE/node-$name.env" /etc/lxc-k0s/node.env
    in_node "$name" -- test -s /etc/lxc-k0s/node.env || die "node.env did not land in $name"
    if is_pve; then
        whost="$host"
        wctid="$ctid"
        if [ "$whost" = local ]; then
            tar -C "$ROOT" -cf - node lib/common.sh | pct exec "$wctid" -- tar -C /opt/lxc-k0s -xf - --strip-components=1
        else
            tar -C "$ROOT" -cf - node lib/common.sh | ssh -o BatchMode=yes "root@$whost" "pct exec $wctid -- tar -C /opt/lxc-k0s -xf - --strip-components=1"
        fi
    else
        tar -C "$ROOT" -cf - node lib/common.sh | "$LXC" exec "$name" -- tar -C /opt/lxc-k0s -xf - --strip-components=1
    fi
    in_node "$name" -- env LXDKUBE_NODE_ENV=/etc/lxc-k0s/node.env bash /opt/lxc-k0s/node.sh prepare \
        >"$STATE/prepare-$name.log" 2>&1 \
        || { tail -n 15 "$STATE/prepare-$name.log" >&2; die "worker prepare failed on $name"; }

    # k0s's placeholder containerd.toml has no LXC deltas: pod sandboxes die with
    # "nsexec: failed to update /proc/self/oom_score_adj: Permission denied" and AppArmor
    # cannot load. Ship the same three settings the kubeadm backend pins (node/containerd-
    # config.toml) as a snippet; k0s imports /etc/k0s/containerd.d/*.toml on every start.
    in_node "$name" -- mkdir -p /etc/k0s/containerd.d
    printf '%s\n' \
        '[plugins."io.containerd.cri.v1.runtime"]' \
        '  disable_apparmor = true' \
        '  restrict_oom_score_adj = true' \
        '' \
        '  [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runc.options]' \
        '    SystemdCgroup = true' \
        >"$STATE/containerd-10-lxc.toml"
    push_file "$name" "$STATE/containerd-10-lxc.toml" /etc/k0s/containerd.d/10-lxc.toml

    # The worker's own k0s.yaml: the cluster-wide spec plus NLLB (the keepalived VIP does not
    # round-robin the konnectivity port, so workers need the local Envoy to reach every
    # controller). k0s reads it at start; a worker already running picks it up on restart.
    cat >"$STATE/k0s-$name.yaml" <<EOF
apiVersion: k0s.k0sproject.io/v1beta1
kind: ClusterConfig
metadata:
  name: lxc-k0s
spec:
  api:
    address: $ip
    k0sApiPort: $K0S_JOIN_PORT
    port: 6443
    sans:
      - $ip
      - $VIP
  network:
    provider: calico
    podCIDR: $POD_CIDR
    serviceCIDR: $SERVICE_CIDR
    clusterDomain: $DNS_DOMAIN
    calico:
      mode: vxlan
      ipAutodetectionMethod: interface=$NODE_INTERFACE
    nodeLocalLoadBalancing:
      enabled: true
      type: EnvoyProxy
    controlPlaneLoadBalancing:
      enabled: true
      type: Keepalived
      keepalived:
        vrrpInstances:
          - virtualIPs: ["$VIP/32"]
            authPass: $K0S_VRRP_PASS
            interface: $NODE_INTERFACE
            virtualRouterID: $K0S_VRRP_ID
  storage:
    type: etcd
    etcd:
      peerAddress: $ip
  telemetry:
    enabled: false
EOF
    push_file "$name" "$STATE/k0s-$name.yaml" /etc/k0s/k0s.yaml
    in_node "$name" -- test -s /etc/k0s/k0s.yaml || die "k0s.yaml did not land in $name"

    if in_node "$name" -- systemctl is-enabled --quiet k0sworker 2>/dev/null; then
        in_node "$name" -- systemctl restart k0sworker
    fi

    if in_node "$name" -- systemctl is-enabled --quiet k0sworker 2>/dev/null; then
        info "$name already runs a k0s worker"
        continue
    fi
    in_node "$FIRST" -- sh -c 'k0s token create --role worker --expiry 1h' \
        >"$STATE/k0s-worker-token" 2>/dev/null
    [ -s "$STATE/k0s-worker-token" ] || die "could not mint a worker join token on $FIRST"
    push_file "$name" "$STATE/k0s-worker-token" /etc/lxc-k0s/worker-token
    info "joining $name as worker (log: $STATE/k0s-$name.log)"
    in_node "$name" -- sh -c 'k0s install worker --token-file /etc/lxc-k0s/worker-token --ignore-pre-flight-checks --start' \
        >"$STATE/k0s-$name.log" 2>&1 \
        || { tail -n 25 "$STATE/k0s-$name.log" >&2; die "k0s worker join failed on $name"; }
    ok "$name joined as a worker"
done
rm -f "$STATE/k0s-worker-token"

workers_ready() {
    [ "$(in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" get nodes --no-headers 2>/dev/null \
        | awk '$2=="Ready"' | wc -l)" -eq "${#WORKER_NAMES[@]}" ]
}
wait_for 420 "${#WORKER_NAMES[@]} worker nodes Ready (Calico + kube-proxy must start on each)" workers_ready

in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" get nodes -o wide
ok "workers are up. Storage for dynamic PVCs: /opt/local-path-provisioner on each worker's mp1 data disk"
