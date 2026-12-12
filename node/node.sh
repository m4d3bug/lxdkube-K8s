#!/usr/bin/env bash
# shellcheck disable=SC1090,SC1091
# Runs INSIDE a master container as root; `lxdkube` pushes the whole node/ directory
# to /opt/lxdkube and invokes it.
#   node.sh prepare    containerd 2.x + kubelet/kubeadm/kubectl, pinned and held; sysctls
#   node.sh preflight  prove the container can host a control plane; exit 1 on any failure
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/common.sh"
. "${LXDKUBE_NODE_ENV:?}"
require_root

K8S_MINOR="v${K8S_VERSION%.*}"   # 1.37.4 -> v1.37, the pkgs.k8s.io repository name

# install_pin PACKAGE UPSTREAM_VERSION -> install the Debian package built from UPSTREAM_VERSION.
install_pin() {
    local pkg=$1 ver=$2 deb
    deb=$(apt-cache madison "$pkg" | awk -v v="^$ver-" '$3 ~ v {print $3; exit}')
    [ -n "$deb" ] || die "no $pkg $ver in the configured apt repositories"
    apt-get "${APT[@]}" install -y -qq "$pkg=$deb" >/dev/null
}

apt_key() {  # apt_key URL FILE
    curl -fsSL --retry 5 "$1" -o "$2"
    chmod 0644 "$2"
}

prepare() {
    export DEBIAN_FRONTEND=noninteractive
    local codename arch stop_timeout
    codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
    arch=$(dpkg --print-architecture)

    # Acquire::Retries: downloads that break on the way are retried instead of ending the run.
    APT=(-o Acquire::Retries=5)
    apt-get "${APT[@]}" update -qq
    # fio, ipset and conntrack are used by the preflight; socat/ebtables/ethtool are what
    # the kubelet and CNI expect on a control-plane node.
    apt-get "${APT[@]}" install -y -qq apt-transport-https ca-certificates curl gpg conntrack ebtables ethtool fio ipset jq socat >/dev/null
    install -m 0755 -d /etc/apt/keyrings

    # containerd 2.x. Debian 13 ships 1.7.24 and Kubernetes 1.38 drops kubelet support
    # for containerd 1.x, so it comes from Docker's repository (includes runc).
    apt_key https://download.docker.com/linux/debian/gpg /etc/apt/keyrings/docker.asc
    echo "deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $codename stable" \
        >/etc/apt/sources.list.d/docker.list

    curl -fsSL --retry 5 "https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/Release.key" | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    chmod 0644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/ /" \
        >/etc/apt/sources.list.d/kubernetes.list
    apt-get "${APT[@]}" update -qq

    install_pin containerd.io "$CONTAINERD_VERSION"
    install_pin kubelet "$K8S_VERSION"
    install_pin kubeadm "$K8S_VERSION"
    install_pin kubectl "$K8S_VERSION"
    apt-get "${APT[@]}" install -y -qq cri-tools >/dev/null
    apt-mark hold containerd.io kubelet kubeadm kubectl >/dev/null

    install -m 0644 "$HERE/containerd-config.toml" /etc/containerd/config.toml
    printf 'runtime-endpoint: unix:///run/containerd/containerd.sock\nimage-endpoint: unix:///run/containerd/containerd.sock\ntimeout: 10\ndebug: false\n' \
        >/etc/crictl.yaml
    systemctl enable containerd >/dev/null 2>&1
    systemctl restart containerd

    install -m 0644 "$HERE/sysctl-99-kubernetes.conf" /etc/sysctl.d/99-kubernetes.conf
    sysctl -q -p /etc/sysctl.d/99-kubernetes.conf
    # kube-proxy and calico-node bind-mount hostPath /lib/modules. A container has no kernel,
    # so the directory does not exist, the hostPath carries no type (the kubelet would create
    # it otherwise), and runc refuses to start a container whose bind-mount source is missing.
    # The directory stays empty: an unprivileged container cannot load modules, the host does.
    install -d /lib/modules
    # On `incus stop` systemd stops every unit of the container at once, the pod containers
    # included. The API server's shutdown blocks on the etcd that is stopping beside it, so
    # systemd has to kill it when this timeout expires; 90 s is its default. PID 1 reads the file
    # when it starts, and a container is already running when it is prepared, so it is made to
    # re-execute. Only when the file changes: on a master that runs pods, a re-executed systemd
    # no longer knows the scopes of the running containers, and the next stop kills them without
    # a SIGTERM. When this file is new, no pod exists yet.
    install -d /etc/systemd/system.conf.d
    stop_timeout=$(printf '[Manager]\nDefaultTimeoutStopSec=%s\n' "$MASTER_STOP_TIMEOUT")
    if [ "$stop_timeout" != "$(cat /etc/systemd/system.conf.d/20-lxdkube-stop-timeout.conf 2>/dev/null || true)" ]; then
        printf '%s\n' "$stop_timeout" >/etc/systemd/system.conf.d/20-lxdkube-stop-timeout.conf
        systemctl daemon-reexec
    fi
    # The kubelet restarts in a loop until kubeadm writes its config: that is expected.
    systemctl enable kubelet >/dev/null 2>&1

    ok "$NODE_NAME: containerd $(containerd --version | awk '{print $3}'), runc $(runc --version | awk '/version/{print $3}'), kubelet $(kubelet --version | awk '{print $2}')"
}

case "${1:-}" in
    prepare) prepare ;;
    preflight) . "$HERE/preflight.sh"; preflight_report ;;
    *) die "usage: node.sh prepare|preflight" ;;
esac
