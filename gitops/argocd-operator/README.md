# Argo CD Operator (OLM)

Installs `argocd-operator.v0.19.0` from the alpha channel with manual InstallPlan approval.
The separately managed ArgoCD CR pins the operand to the existing Argo CD v3.6.7 release.

The Subscription enables declarative namespace management and marks `argocd` as a cluster-config
namespace. This preserves the original cluster-scoped GitOps permissions. The instance's
NamespaceManagement CRs cover every destination used by the app-of-apps. Bootstrap also clears
the seed server's legacy args during adoption and waits for every replacement workload to roll out.
