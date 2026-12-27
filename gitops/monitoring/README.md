# Monitoring

Prometheus, Alertmanager and Grafana from kube-prometheus-stack 96.11.0. PVCs use local-path;
Grafana is exposed at `192.168.99.24`. The admin password comes from the out-of-band
`monitoring/grafana-admin` Secret, not from this repository.
