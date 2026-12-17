#!/usr/bin/env bash
# Exercise the real bootstrap control flow with a disposable host and three simulated masters.
set -euo pipefail
export REPO
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lab=$(mktemp -d "${TMPDIR:-/tmp}/lxdkube-test.XXXXXXXX")
trap 'if [ "$?" -ne 0 ]; then tail -n 25 "$lab/log" "$lab/calls" >&2 || true; fi; rm -rf "$lab"' EXIT
mkdir -p "$lab"/{host,lib,state,kcp1,kcp2,kcp3}
cp "$REPO/host/bootstrap.sh" "$lab/host/"
cp "$REPO/lib/common.sh" "$lab/lib/"
ln -s /usr/bin/true "$lab/host/preflight.sh"
ln -s "$REPO/node" "$lab/node"
ln -s "$REPO/cni" "$lab/cni"
touch "$lab/state/calico.yaml"
cat >"$lab/lib/cluster.sh" <<'EOF'
. "$REPO/lib/cluster.sh"
ROOT=$PWD
STATE=$PWD/state
LXC=true
require_root() { :; }
require_incus() { :; }
running() { :; }
push_node_tree() { :; }
pull_file() { touch "$3"; }
openssl() { :; }
sleep() { SECONDS=$((SECONDS + 60)); }
curl() {
    [ ! -f vip-outage ] || return 28
    # On resume, require the designated holder's manifest before the VIP can answer.
    [ -s "${HOLDER:-kcp1}/etc/kubernetes/manifests/kube-vip.yaml" ] || return 7
    echo ok
}
push_file() {
    if [[ $3 == /etc/kubernetes/manifests/* ]]; then
        if [ "${INTERRUPT:-}" = "$1" ]; then
            echo partial >"$1$3"
            die "interrupted on $1"
        fi
        cp "$2" "$1$3"
    fi
}
in_node() {
    local node=$1
    shift 2
    echo "$node $*" >>calls
    case "$*" in
        'test -f /etc/kubernetes/admin.conf') test -f "$node/admin.conf" ;;
        'test -s '*) test -s "$node$3" ;;
        'mkdir -p '*) mkdir -p "$node$3" ;;
        'mv -f '*) mv -f "$node$3" "$node$4" ;;
        'rm -rf '*|'ctr image pull '*|'kubectl '*apply*) : ;;
        'ctr run '*) echo manifest ;;
        'kubeadm init --config '*|'kubeadm join '*) touch "$node/admin.conf" ;;
        'kubeadm token create') echo token ;;
        'kubeadm init phase '*) printf '%064d\n' 1 ;;
        'kubectl '*get\ nodes)
            if [ -f transient ]; then rm transient; return 1; fi
            [ ! -f outage ] ;;
        'kubectl '*get\ nodes*) printf '%s Ready\n' kcp1 kcp2 kcp3 ;;
        'kubectl '*calico-node*) echo 3 ;;
        'kubectl '*coredns*) echo 2 ;;
        *) die "unexpected command on $node: $*" ;;
    esac
}
EOF

cd "$lab"
export LXDKUBE_ENV="$REPO/cluster.env"
bootstrap() { bash host/bootstrap.sh >log 2>&1; }
manifest=/etc/kubernetes/manifests/kube-vip.yaml
for node in kcp1 kcp2 kcp3; do
    if INTERRUPT=$node bootstrap; then exit 1; fi
    grep -q "interrupted on $node" log
    test -f "$node/admin.conf"
    test ! -e "$node$manifest"
done
# A successful join must be repaired even when no more joins are pending.
touch transient
HOLDER=kcp3 bootstrap
for node in kcp1 kcp2 kcp3; do
    cmp "${node}$manifest" state/kube-vip.yaml
    test ! -e "state/kubeadm-join-$node.yaml"
done
test "$(grep -c 'kubeadm init --config' calls)" -eq 1
test "$(grep -c 'kubeadm join ' calls)" -eq 2
test "$(grep -c 'kubeadm token create' calls)" -eq 2
test "$(grep -c 'get nodes$' calls)" -eq 4
if grep -q 'kubeadm reset' calls; then exit 1; fi

for failure in vip-outage outage; do
    : >calls
    touch "$failure"
    if bootstrap; then exit 1; fi
    grep -q 'timed out after 180s' log
    if grep -Eq 'kubeadm | apply | mv -f ' calls; then exit 1; fi
    rm "$failure"
done
bootstrap
if grep -Eq 'kubeadm | mv -f ' calls; then exit 1; fi
echo 'bootstrap retry tests passed'
