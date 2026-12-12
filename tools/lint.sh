#!/usr/bin/env bash
# Lint the repository: shellcheck on the shell files, yamllint on the YAML files.
# Needs shellcheck and yamllint on PATH. The same script runs in CI (.github/workflows/lint.yml).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# -x: follow the sourced files, so that lib/ and validate/lib.sh are checked with their users.
find . -type f \( -name '*.sh' -o -name lxdkube \) -not -path './.git/*' | sort \
    | xargs shellcheck -x -S style

# A *.tmpl file is a template, not YAML, until its @@NAME@@ placeholders are replaced. It is
# linted as rendered, which is the document kubeadm, Incus and kubectl will read.
rendered=$(mktemp -d)
trap 'rm -rf "$rendered"' EXIT
for t in node/*.tmpl cni/calico/*.tmpl host/k8s-cp-profile.yaml validate/netcheck.yaml; do
    sed 's/@@[A-Z0-9_]*@@/placeholder/g' "$t" >"$rendered/$(basename "$t" .tmpl)"
done
yamllint -c .yamllint.yaml . "$rendered"
echo "lint: shellcheck and yamllint are clean"
