# OLM (Operator Lifecycle Manager)

Installs upstream OLM `v0.46.0`: `olm` and `operators` namespaces, NetworkPolicies,
`olm-operator`, `catalog-operator`, `packageserver` CSV, `global-operators`
OperatorGroup, and the official `operatorhubio-catalog` CatalogSource
(`quay.io/operatorhubio/catalog:latest`, polled every 60m).

OKD Console 4.22 automatically activates `Operators -> OperatorHub / Installed Operators`
once the OLM `ClusterServiceVersion` CRD and `packageserver` APIService are available.
