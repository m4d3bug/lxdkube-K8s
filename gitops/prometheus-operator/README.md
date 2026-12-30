# Prometheus Operator (OLM)

OLM installs `prometheusoperator.v0.70.0` from the beta channel with manual InstallPlan
approval. The chart-managed operator is disabled, while the existing Prometheus and
Alertmanager CRs, PVCs, Services, rules, node-exporter and kube-state-metrics remain intact.

The v0.70.0 control plane does not support Prometheus major version 3. The chart therefore pins
both `prometheusSpec.version` and `prometheusSpec.image.tag` to `v2.53.5`. OLM adopted the
existing APIs without replacing their CRDs; the CRD annotation remains at operator version
0.96.0. Do not raise the Prometheus image without first moving the OLM control plane to a
compatible release.
