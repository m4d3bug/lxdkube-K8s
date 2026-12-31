#!/usr/bin/env bash
# Cold-start a temporary seed Argo CD, then let the pinned OLM Operator adopt it.
# Run on a controller (k0s kubectl) or any host with cluster-admin kubectl.
# Optional secret inputs, exported before a rebuild:
#   ARGOCD_ADMIN_SECRET_FILE=/path/argocd-initial-admin-secret.yaml
#   GITLAB_SECRETS_FILE=/path/gitlab-secrets.yaml
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if command -v kubectl >/dev/null 2>&1; then
    KC=(kubectl)
elif command -v k0s >/dev/null 2>&1; then
    KC=(k0s kubectl --kubeconfig /var/lib/k0s/pki/admin.conf)
else
    echo "kubectl or k0s kubectl is required" >&2
    exit 1
fi
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

info() { printf '[..] %s\n' "$*" >&2; }
ok() { printf '[ok] %s\n' "$*" >&2; }

restore_secret() {
    local file=$1 namespace=$2 name=$3 json doc
    [ -n "$file" ] && [ -f "$file" ] || return 0
    # kubectl converts a YAML export to JSON; jq strips UID/resourceVersion and selects
    # only the requested Secret from either a List or a single-object document.
    json=$("${KC[@]}" apply --dry-run=client -f "$file" -o json 2>/dev/null)
    doc=$(printf '%s\n' "$json" | jq -c --arg n "$name" 'if .kind == "List" then .items[] else . end
        | select(.metadata.name == $n)
        | {apiVersion: "v1", kind: "Secret", metadata: {name: $n}, data: .data, type: (.type // "Opaque")}')
    [ -n "$doc" ] || return 0
    printf '%s\n' "$doc" | "${KC[@]}" -n "$namespace" apply -f - >/dev/null
    ok "restored secret $namespace/$name"
}

info "installing temporary seed Argo CD v3.6.7"
"${KC[@]}" create namespace argocd --dry-run=client -o yaml | "${KC[@]}" apply -f - >/dev/null
"${KC[@]}" -n argocd apply --server-side --force-conflicts \
    -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml >/dev/null
"${KC[@]}" -n argocd rollout status deployment/argocd-server --timeout=300s >/dev/null

restore_secret "${ARGOCD_ADMIN_SECRET_FILE:-}" argocd argocd-initial-admin-secret

for ns in gitlab monitoring; do
    "${KC[@]}" create namespace "$ns" --dry-run=client -o yaml | "${KC[@]}" apply -f - >/dev/null
done
for name in gitlab-object-storage gitlab-registry-storage gitlab-gitlab-initial-root-password; do
    restore_secret "${GITLAB_SECRETS_FILE:-}" gitlab "$name"
done
for name in gitlab-object-storage gitlab-registry-storage; do
    "${KC[@]}" -n gitlab get secret "$name" >/dev/null 2>&1 \
        || { echo "missing gitlab/$name; set GITLAB_SECRETS_FILE before bootstrap" >&2; exit 1; }
done

CREDENTIAL_FILE=${CREDENTIAL_FILE:-/var/lib/lxc-k0s/gitops-credentials}
if ! "${KC[@]}" -n monitoring get secret grafana-admin >/dev/null 2>&1; then
    command -v openssl >/dev/null 2>&1 || { echo "openssl is required" >&2; exit 1; }
    password=$(openssl rand -base64 24 | tr -d '\n')
    "${KC[@]}" -n monitoring create secret generic grafana-admin \
        --from-literal=admin-user=admin --from-literal="admin-password=$password" >/dev/null
    install -m 0700 -d "$(dirname "$CREDENTIAL_FILE")" 2>/dev/null || mkdir -p "$(dirname "$CREDENTIAL_FILE")"
    printf 'grafana admin password: %s\n' "$password" >>"$CREDENTIAL_FILE"
    chmod 0600 "$CREDENTIAL_FILE"
    ok "created monitoring/grafana-admin; credentials saved to $CREDENTIAL_FILE"
fi

# cloudflared tunnel token (out-of-band; never committed to Git)
if [ -n "${CLOUDFLARED_TUNNEL_TOKEN_FILE:-}" ] && [ -f "${CLOUDFLARED_TUNNEL_TOKEN_FILE}" ]; then
    "${KC[@]}" create namespace cloudflared --dry-run=client -o yaml | "${KC[@]}" apply -f - >/dev/null
    "${KC[@]}" -n cloudflared create secret generic cloudflared-token \
        --from-file=token="${CLOUDFLARED_TUNNEL_TOKEN_FILE}" >/dev/null
    ok "created cloudflared/cloudflared-token"
fi

info "installing the lxc-k0s-core app-of-apps"
"${KC[@]}" apply -f "$ROOT/gitops/root-application.yaml"
ok "Argo CD is reconciling core applications from $ROOT/gitops/applications"

# The Operator subscription is Manual so later upgrades stay reviewed. Bootstrap approves only
# the exact initial version it pins, never another InstallPlan or a floating catalog version.
info "waiting for the pinned Argo CD Operator v0.19.0 InstallPlan"
plan=
for _ in $(seq 1 120); do
    plan=$("${KC[@]}" -n operators get installplan -o json 2>/dev/null | jq -r \
        '.items[] | select(.spec.clusterServiceVersionNames | index("argocd-operator.v0.19.0")) | .metadata.name' \
        | head -n 1)
    [ -z "$plan" ] || break
    sleep 5
done
[ -n "$plan" ] || { echo "pinned Argo CD Operator InstallPlan did not appear" >&2; exit 1; }
approved=$("${KC[@]}" -n operators get installplan "$plan" -o jsonpath='{.spec.approved}')
if [ "$approved" != true ]; then
    "${KC[@]}" -n operators patch installplan "$plan" --type merge \
        -p '{"spec":{"approved":true}}' >/dev/null
    ok "approved only $plan for argocd-operator.v0.19.0"
fi
"${KC[@]}" -n operators rollout status deployment/argocd-operator-controller-manager --timeout=300s >/dev/null

# A fresh root app initially renders the instance Application before its CRD exists. Refresh it
# after the Operator is ready, then wait until the seed has been adopted and all components run.
"${KC[@]}" apply -f "$ROOT/gitops/argocd-instance/namespaces.yaml"
"${KC[@]}" -n argocd annotate application argocd-instance argocd.argoproj.io/refresh=hard --overwrite >/dev/null
# Operator v0.19.0 leaves the seed's legacy args in place when it adopts the Deployment.
# Clear them only after its command is present; otherwise v3.6.7 receives a duplicate binary path.
for _ in $(seq 1 60); do
    command=$("${KC[@]}" -n argocd get deployment argocd-server \
        -o jsonpath='{.spec.template.spec.containers[0].command[0]}' 2>/dev/null || true)
    [ "$command" != argocd-server ] || break
    sleep 5
done
[ "$command" = argocd-server ] || { echo "Operator did not render the Argo CD server command" >&2; exit 1; }
"${KC[@]}" -n argocd patch deployment argocd-server --type strategic \
    -p '{"spec":{"template":{"spec":{"containers":[{"name":"argocd-server","args":[]}]}}}}' >/dev/null

phase=
for _ in $(seq 1 120); do
    phase=$("${KC[@]}" -n argocd get argocd argocd -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$phase" != Available ] || break
    sleep 5
done
[ "$phase" = Available ] || { echo "Operator-managed Argo CD did not become Available" >&2; exit 1; }
ok "Operator-managed Argo CD v3.6.7 is Available"
for resource in deployment/argocd-server deployment/argocd-repo-server deployment/argocd-redis \
    deployment/argocd-dex-server deployment/argocd-applicationset-controller \
    deployment/argocd-notifications-controller statefulset/argocd-application-controller; do
    "${KC[@]}" -n argocd rollout status "$resource" --timeout=300s >/dev/null
done
"${KC[@]}" -n argocd get applications
