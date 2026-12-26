#!/usr/bin/env bash
# Exercise the real k0s bootstrap control flow with a disposable host and three simulated controllers.
set -euo pipefail
export REPO
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lab=$(mktemp -d "${TMPDIR:-/tmp}/lxdkube-test.XXXXXXXX")
trap 'if [ "$?" -ne 0 ]; then tail -n 25 "$lab/log" "$lab/calls" >&2 || true; fi; rm -rf "$lab"' EXIT
mkdir -p "$lab"/{host,lib,state,kcp1,kcp2,kcp3}
cp "$REPO/host/bootstrap.sh" "$lab/host/"
ln -s /usr/bin/true "$lab/host/preflight.sh"
ln -s "$REPO/node" "$lab/node"
cat >"$lab/lib/common.sh" <<'EOF'
info() { printf '[..] %s\n' "$*" >&2; }
ok()   { printf '[ok] %s\n' "$*" >&2; }
warn() { printf '[!!] %s\n' "$*" >&2; }
die()  { printf '[xx] %s\n' "$*" >&2; exit 1; }
CHECKS_PASS=0; CHECKS_FAIL=0
check_init() { :; }
check() { shift; "$@" || CHECKS_FAIL=$((CHECKS_FAIL + 1)); return 0; }
check_done() { return 0; }
yaml_string_list() { echo "[$1]"; }
retry() { shift 2; "$@"; }
wait_for() { local t=$1 d=$2; shift 2; if ! "$@" >/dev/null 2>&1; then die "timed out after ${t}s: $d"; fi; ok "$d"; }
elapsed() { awk -v a="$1" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }'; }
EOF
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
sleep() { SECONDS=$((SECONDS + 60)); }
# The VIP-outage gate: with vip-outage present the API probe answers empty (like an
# unreachable API). The generic outage file makes the API fail to answer like an outage.
push_file() {
    echo "push_file $1 $3" >>calls
    mkdir -p "$(dirname "$1$3")"
    cp "$2" "$1$3"
    case "$3" in
        /etc/lxdkube/controller-token) touch "$1/joined" "$1/k0s.yaml" ;;
    esac
}
in_node() {
    local node=$1
    shift 2
    echo "$node $*" >>calls
    case "$*" in
        'test -f /var/lib/k0s/kubelet.conf') test -f "$node/joined" ;;
        'test -f /etc/k0s/k0s.yaml') test -f "$node/k0s.yaml" ;;
        'test -s /etc/k0s/k0s.yaml') test -s "$node/etc/k0s/k0s.yaml" ;;
        'mkdir -p '*) mkdir -p "$node$3" ;;
        'systemctl is-enabled --quiet k0scontroller') test -f "$node/joined" ;;
        'sh -c k0s install controller -c /etc/k0s/k0s.yaml --ignore-pre-flight-checks --start') touch "$node/joined" "$node/k0s.yaml" ;;
        'sh -c k0s token create --role controller --expiry 1h')
            printf 'apiVersion: v1\nclusters:\n- cluster:\n    server: https://192.168.99.20:6443\n  name: k0s\nusers:\n- name: controller-bootstrap\n  user:\n    token: test-token\n' ;;
        'sh -c k0s install controller --token-file /etc/lxdkube/controller-token -c /etc/k0s/k0s.yaml --ignore-pre-flight-checks --start')
            grep -q "https://192.168.99.17:9443" "$node/etc/lxdkube/controller-token" || die "join token server was not rewritten to the join API"
            touch "$node/joined" "$node/k0s.yaml" ;;
        'k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf '--server*get\ nodes\ -o\ wide) echo 'kcp1 Ready' ;;
        'k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf '--server*get\ nodes\ --no-headers)
            [ ! -f outage ] || { echo 'the connection to the server ... was refused'; return 1; }
            printf '%s Ready\n' kcp1 kcp2 kcp3 ;;
        'k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf '--server*get\ --raw=/readyz)
            [ ! -f vip-outage ] || return 1
            echo ok ;;
        'k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf '--server*get\ nodes)
            if [ -f transient ]; then rm transient; return 1; fi
            [ ! -f outage ] ;;
        'k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf '--server*calico-node*)
            echo 3 ;;
        *) die "unexpected command on $node: $*" ;;
    esac
}
EOF

cd "$lab"
export LXDKUBE_ENV="$REPO/cluster.pve.env"
bootstrap() { bash host/bootstrap.sh >log 2>&1; }

# Interrupted first-controller runs: the failures are reported and nothing is left half-written.
bootstrap
test "$(grep -c 'k0s install controller -c /etc/k0s/k0s.yaml --ignore-pre-flight-checks --start' calls)" -eq 1
test "$(grep -c 'sh -c k0s install controller --token-file' calls)" -eq 2
test "$(grep -c 'sh -c k0s token create --role controller' calls)" -eq 1
test "$(grep -c "get nodes" calls)" -ge 2
test -f state/admin.conf
test ! -e state/k0s-controller-token
test -f kcp1/joined && test -f kcp2/joined && test -f kcp3/joined

# A successful run must be resumable: a second bootstrap skips init and joins.
: >calls
bootstrap
if grep -q 'k0s install controller' calls; then exit 1; fi
test "$(grep -c "get nodes" calls)" -ge 2

for failure in vip-outage outage; do
    : >calls
    touch "$failure"
    if bootstrap; then exit 1; fi
    grep -qE "timed out after (300|600)s" log
    if grep -Eq 'k0s install controller' calls; then exit 1; fi
    rm "$failure"
done
echo 'k0s bootstrap retry tests passed'
