# Argo CD instance

The OLM Operator adopts the existing same-named Argo CD v3.6.7 resources. TLS stays enabled;
the separate `argocd-ingress` Application remains the only public Ingress definition.

Dex remains enabled with an explicit empty connector list, matching the previous idle Dex
deployment. Admin credentials and the server secret key are preserved; the Operator manages
TLS and the Dex client secret. NamespaceManagement is enabled explicitly by the Subscription.
