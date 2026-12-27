# AWX Operator

Uses awx-operator 2.19.1 with two explicit image overrides: the removed
`gcr.io/kubebuilder/kube-rbac-proxy` image is replaced by `quay.io/brancz/kube-rbac-proxy`, and
the operator itself is pinned to `2.19.1` instead of `latest`.
