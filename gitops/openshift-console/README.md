# OKD Console (openshift-console)

OKD web console on k0s. Key deviation from an OpenShift install: the console
authenticates with a **long-lived service-account token Secret** (not a projected
token; k0s projected tokens expire in ~1h and the console never refreshes them),
bound to `cluster-admin` for this homelab. No `--service-ca-file` (k0s has no
OpenShift service-ca); exposed through ingress-nginx at
`console-openshift-console.apps.lxc-k0s.m4d3bug.com` and Cloudflare Access.

Rotate the token: delete the `openshift-console-token` Secret, the token
controller recreates it, then `kubectl rollout restart deploy/openshift-console`.
