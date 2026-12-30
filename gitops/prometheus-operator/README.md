# Prometheus Operator (OLM)

OLM installs `prometheusoperator.v0.70.0` from the beta channel with manual InstallPlan
approval. The chart-managed operator is disabled, while the existing Prometheus and
Alertmanager CRs, PVCs, Services, rules, node-exporter and kube-state-metrics remain intact.
