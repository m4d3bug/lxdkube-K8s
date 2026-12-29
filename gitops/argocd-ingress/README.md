# Argo CD ingress

Exposes `argocd.apps.lxc-k0s.m4d3bug.com` through ingress-nginx. The default Argo CD server uses TLS,
so nginx proxies to service port 443 with backend protocol HTTPS.
