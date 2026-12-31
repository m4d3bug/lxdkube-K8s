# GitLab Operator (OLM)

Installs `gitlab-operator-kubernetes.v3.7.0` in OwnNamespace mode. The existing GitLab
chart remains untouched until its chart values and persistent state can be handed over
without regenerating credentials or recreating PVCs.
