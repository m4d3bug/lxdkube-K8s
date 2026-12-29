#!/usr/bin/env bash
# shellcheck disable=SC1090,SC1091
# Runs INSIDE a controller/worker container as root; `lxc-k0s` pushes the whole node/
# directory to /opt/lxc-k0s and invokes it.
#   node.sh prepare    download the pinned k0s binary, hold it, sysctls, sandbox probe
#   node.sh preflight  prove the container can host a control plane; exit 1 on any failure
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
. "${LXDKUBE_NODE_ENV:?}"
require_root

# K0S_VERSION arrives from the env file the host pushes; strip a possible v prefix. Release
# tags and file names carry the v; the URL-encoded '+' separates the k0s build suffix.
K0S_VERSION=${K0S_VERSION#v}
K0S_URL="https://github.com/k0sproject/k0s/releases/download/v${K0S_VERSION/+/%2B}/k0s-v${K0S_VERSION/+/%2B}-amd64"

prepare() {
    export DEBIAN_FRONTEND=noninteractive
    APT=(-o Acquire::Retries=5)
    apt-get "${APT[@]}" update -qq
    # curl verifies the download checksum, jq reads the containerd config, conntrack and the
    # iptables tools are what the preflight and kube-proxy/CNI use; socat/ethtool/ebtables are
    # the kubelet's expectation on a control-plane node.
    apt-get "${APT[@]}" install -y -qq ca-certificates curl conntrack ebtables ethtool fio ipset jq socat >/dev/null

    # The pinned k0s binary, checksum-verified. k0s ships its own containerd, runc, kubelet,
    # kube-proxy, CNI plugins, konnectivity and keepalived: nothing else to install or hold.
    if [ -x /usr/local/bin/k0s ] && echo "$K0S_SHA256  /usr/local/bin/k0s" | sha256sum -c - >/dev/null 2>&1; then
        ok "$NODE_NAME: pinned k0s $K0S_VERSION already installed"
    else
        info "downloading k0s $K0S_VERSION"
        curl -fsSL --retry 5 -o /usr/local/bin/k0s.download "$K0S_URL"
        echo "$K0S_SHA256  /usr/local/bin/k0s.download" | sha256sum -c - >/dev/null \
            || die "checksum mismatch for k0s $K0S_VERSION"
        install -m 0755 /usr/local/bin/k0s.download /usr/local/bin/k0s
        rm -f /usr/local/bin/k0s.download
    fi
    ln -sf /usr/local/bin/k0s /usr/bin/k0s 2>/dev/null || true

    install -m 0644 "$HERE/sysctl-99-kubernetes.conf" /etc/sysctl.d/99-kubernetes.conf
    sysctl -q -p /etc/sysctl.d/99-kubernetes.conf || true
    # calico-node bind-mounts hostPath /lib/modules. A container has no kernel, so the
    # directory does not exist, the hostPath carries no type (the kubelet would create it
    # otherwise), and runc refuses to start a container whose bind-mount source is missing.
    # The directory stays empty: an unprivileged container cannot load modules, the host does.
    install -d /lib/modules
    install -d /etc/cni/net.d /opt/cni/bin

    # On `pct stop` systemd stops every unit of the container at once. The API server's
    # shutdown blocks on the etcd that is stopping beside it, so systemd has to kill it when
    # this timeout expires; 90 s is its default. PID 1 reads the file when it starts, and a
    # container is already running when it is prepared, so it is made to re-execute. Only when
    # the file changes: on a controller running pods, a re-executed systemd no longer knows the
    # scopes of the running containers, and the next stop kills them without a SIGTERM.
    install -d /etc/systemd/system.conf.d
    stop_timeout=$(printf '[Manager]\nDefaultTimeoutStopSec=%s\n' "$MASTER_STOP_TIMEOUT")
    if [ "$stop_timeout" != "$(cat /etc/systemd/system.conf.d/20-lxc-k0s-stop-timeout.conf 2>/dev/null || true)" ]; then
        printf '%s\n' "$stop_timeout" >/etc/systemd/system.conf.d/20-lxc-k0s-stop-timeout.conf
        systemctl daemon-reexec
    fi

    ok "$NODE_NAME: k0s $(k0s version), containerd+etcd embedded"
}

case "${1:-}" in
    prepare) prepare ;;
    preflight) . "$HERE/preflight.sh"; preflight_report ;;
    *) die "usage: node.sh prepare|preflight" ;;
esac
