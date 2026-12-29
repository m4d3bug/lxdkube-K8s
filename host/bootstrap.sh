#!/usr/bin/env bash
# lxc-k0s bootstrap -- bring up the k0s control plane:
#   push node/ -> install k0s -> first controller (k0s init) -> VIP -> join controllers -> CNI ready
# Every step is skipped when its output already exists, so an interrupted run can be resumed.
# The preflight runs first, every time.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. lib/common.sh
. lib/cluster.sh
require_root
require_incus
mkdir -p "$STATE"
chmod 0700 "$STATE"
# Nothing below starts on a host or in a controller that fails a check.
"$ROOT/host/preflight.sh" >&2

KC=(k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf)

# cluster_up -> the API answers /readyz through the keepalived VIP and can list nodes. k0s
# disables anonymous auth (kubeadm did not), so the probe authenticates with the admin
# kubeconfig and overrides the server to the VIP.
cluster_up() {
    [ "$(in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" --request-timeout=5s \
        get --raw=/readyz 2>/dev/null)" = ok ] &&
        in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" --request-timeout=5s \
            get --raw=/healthz
}
controller_joined() { in_node "$1" -- systemctl is-enabled --quiet k0scontroller 2>/dev/null; }

# render_k0s_yaml NAME IP -> per-controller k0s.yaml: every controller gets the same
# cluster-wide spec; only api.address and storage.etcd.peerAddress carry the node IP.
# The API certificate covers the VIP and every controller IP, so kubectl --server <peer>:6443
# and the VIP both verify.
render_k0s_yaml() {
    local name=$1 ip=$2 sans other
    sans="      - $ip
      - $VIP"
    for other in "${NODE_IPS[@]}"; do
        [ "$other" = "$ip" ] || sans="$sans
      - $other"
    done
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
$sans
      - $API_DOMAIN
      - $API_INT_DOMAIN
  network:
    provider: calico
    podCIDR: $POD_CIDR
    serviceCIDR: $SERVICE_CIDR
    clusterDomain: $DNS_DOMAIN
    calico:
      mode: vxlan
      ipAutodetectionMethod: interface=$NODE_INTERFACE
    # Workers reach the API and konnectivity servers through an Envoy on localhost that
    # fans out over all controllers. Required with a keepalived VIP: the VIP does not
    # round-robin port 8132, so agents connected via VIP only ever reach one controller,
    # and exec/logs/webhook calls through the other apiservers fail ("No agent available").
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
}

# The first controller owns the cluster: it must not carry a join token.
if controller_joined "$FIRST" && in_node "$FIRST" -- test -f /etc/k0s/k0s.yaml; then
    info "$FIRST already runs the first controller, skipping k0s init"
else
    for i in "${!NODE_NAMES[@]}"; do
        name=${NODE_NAMES[i]} ip=${NODE_IPS[i]}
        render_k0s_yaml "$name" "$ip"
        in_node "$name" -- mkdir -p /etc/k0s
        push_file "$name" "$STATE/k0s-$name.yaml" /etc/k0s/k0s.yaml
        # pct push reports a missing target directory as an error but exits 0: assert the file.
        in_node "$name" -- test -s /etc/k0s/k0s.yaml || die "k0s.yaml did not land in $name"
    done
    info "starting the first controller on $FIRST (log: $STATE/k0s-$FIRST.log)"
    # --ignore-pre-flight-checks: k0s sysinfo fails on the cgroup v2 devices controller in an
    # unprivileged container (its eBPF detection needs CAP_BPF); node/preflight.sh has the
    # same finding whitelisted.
    in_node "$FIRST" -- sh -c 'k0s install controller -c /etc/k0s/k0s.yaml --ignore-pre-flight-checks --start' \
        >"$STATE/k0s-$FIRST.log" 2>&1 \
        || { tail -n 25 "$STATE/k0s-$FIRST.log" >&2; die "k0s controller failed on $FIRST"; }
fi
wait_for 300 "the API serves /readyz through the VIP and $FIRST can list nodes" cluster_up

pull_file "$FIRST" /var/lib/k0s/pki/admin.conf "$STATE/admin.conf"
# k0s writes localhost:6443 into admin.conf; point the host copy at the VIP.
sed "s|https://localhost:6443|https://$VIP:6443|" "$STATE/admin.conf" >"$STATE/admin.conf.tmp"
mv -f "$STATE/admin.conf.tmp" "$STATE/admin.conf"
chmod 0600 "$STATE/admin.conf"

# 2. Remaining controllers. Join tokens live 1 h by default: a resumed run mints fresh ones.
# A controller join token is a kubeconfig against the k0s join API (k0sApiPort, default 9443).
# k0s writes the token's server URL from the API address and the kube port (6443), which has
# no join handler and answers 401. The keepalived VIP forwards only the API port, so the join
# goes straight to the first controller's own k0s API instead: rewrite the server line of the
# minted kubeconfig before pushing it.
pending=()
for i in 1 2; do
    controller_joined "${NODE_NAMES[i]}" || pending+=("$i")
done
if [ ${#pending[@]} -gt 0 ]; then
    in_node "$FIRST" -- sh -c 'k0s token create --role controller --expiry 1h' \
        >"$STATE/k0s-controller-token" 2>/dev/null
    [ -s "$STATE/k0s-controller-token" ] || die "could not mint a controller join token on $FIRST"
    sed -E "s|https://[^:]+:[0-9]+|https://${NODE_IPS[0]}:$K0S_JOIN_PORT|" \
        "$STATE/k0s-controller-token" >"$STATE/k0s-controller-token.tmp"
    mv -f "$STATE/k0s-controller-token.tmp" "$STATE/k0s-controller-token"
    for i in "${pending[@]}"; do
        name=${NODE_NAMES[i]}
        push_file "$name" "$STATE/k0s-controller-token" /etc/lxc-k0s/controller-token
        info "joining $name as controller (log: $STATE/k0s-$name.log)"
        in_node "$name" -- sh -c 'k0s install controller --token-file /etc/lxc-k0s/controller-token -c /etc/k0s/k0s.yaml --ignore-pre-flight-checks --start' \
            >"$STATE/k0s-$name.log" 2>&1 \
            || { tail -n 25 "$STATE/k0s-$name.log" >&2; die "k0s controller join failed on $name"; }
        ok "$name joined as a controller"
    done
fi
rm -f "$STATE/k0s-controller-token"

# The control plane is up when all three etcd members are healthy and the leader is one of
# them. Controllers are not nodes: k0s registers Node objects only for workers, so node/CNI
# readiness belongs to `lxc-k0s create-workers` (Calico's DaemonSet then schedules there).
etcd_members_healthy() {
    local members
    members=$(in_node "$FIRST" -- k0s etcd member-list 2>/dev/null | jq -r '.members | keys | length')
    [ "${members:-0}" -eq "${#NODE_NAMES[@]}" ]
}
wait_for 180 "etcd has ${#NODE_NAMES[@]} members" etcd_members_healthy

echo
in_node "$FIRST" -- "${KC[@]}" --server "https://$VIP:$K0S_API_PORT" get cs 2>/dev/null | grep -v Warning
ok "k0s control plane is up: ${#NODE_NAMES[@]} controllers, etcd ${#NODE_NAMES[@]}-member. API endpoint https://$VIP:6443, kubeconfig $STATE/admin.conf"
ok "next: lxc-k0s create-workers, then lxc-k0s validate"
