#!/usr/bin/env bash
# Installs cert-manager (pinned) into the lab cluster; values keys are detected from the chart, not guessed.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
helm repo update jetstack >/dev/null
vals="$(helm show values jetstack/cert-manager --version "$DBL_CERTMANAGER_VERSION")"
if   grep -qE '^crds:' <<<"$vals";        then crd=(--set crds.enabled=true)
elif grep -qE '^installCRDs:' <<<"$vals"; then crd=(--set installCRDs=true)
else echo "REFUSING: cannot find a CRD install key (crds / installCRDs) in the chart values" >&2; exit 1; fi
if ! { grep -qE '^resources:' <<<"$vals" && grep -qE '^webhook:' <<<"$vals" && grep -qE '^cainjector:' <<<"$vals"; }; then
  echo "REFUSING: chart values lack resources/webhook/cainjector keys" >&2; exit 1
fi

helm upgrade --install dbl-cert-manager jetstack/cert-manager \
  --kube-context "$DBL_CONTEXT" --namespace "$DBL_CERTMANAGER_NAMESPACE" --create-namespace \
  --version "$DBL_CERTMANAGER_VERSION" "${crd[@]}" \
  --set resources.requests.cpu=25m --set resources.requests.memory=64Mi --set resources.limits.cpu=200m --set resources.limits.memory=128Mi \
  --set webhook.resources.requests.cpu=25m --set webhook.resources.requests.memory=32Mi --set webhook.resources.limits.cpu=100m --set webhook.resources.limits.memory=64Mi \
  --set cainjector.resources.requests.cpu=25m --set cainjector.resources.requests.memory=64Mi --set cainjector.resources.limits.cpu=100m --set cainjector.resources.limits.memory=128Mi \
  --wait --timeout 5m

echo "--- ACTUAL container resources (every container must have a memory limit) ---"
kd -n "$DBL_CERTMANAGER_NAMESPACE" get pods -o json | jq -r '.items[] | .metadata.name as $p | .spec.containers[] | "\($p)/\(.name): \(.resources | tojson)"'
missing="$(kd -n "$DBL_CERTMANAGER_NAMESPACE" get pods -o json | jq '[.items[].spec.containers[] | select(.resources.limits.memory == null)] | length')"
[ "$missing" = "0" ] || { echo "FAIL: $missing container(s) without a memory limit" >&2; exit 1; }
