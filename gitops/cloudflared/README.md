# cloudflared

Cloudflare Tunnel connector (2 replicas, spread across workers). The tunnel and
its `*.apps.lxc-k0s.m4d3bug.com` ingress rules are managed remotely in the
Cloudflare dashboard; this Deployment only supplies connectors with
`TUNNEL_TOKEN` (out-of-band Secret created by `gitops/bootstrap.sh`).
