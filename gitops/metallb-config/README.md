# MetalLB address pools

`ingress-pool` auto-assigns `192.168.99.21`. `reserved-pool` holds Grafana `.24` and GitLab SSH
`.25` with `autoAssign: false`; those addresses are requested by explicit Service annotations.
