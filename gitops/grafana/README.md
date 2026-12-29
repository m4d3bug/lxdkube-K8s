# Grafana (Operator-managed)

Managed by `grafana-operator` (`grafana.integreatly.org/v1beta1`) in namespace
`monitoring`. Reuses the out-of-band `monitoring/grafana-admin` Secret, exposes
port 80 on MetalLB `192.168.99.24` alongside internal port 3000, and routes
`grafana.apps.lxc-k0s.m4d3bug.com` via ingress-nginx.
