#!/usr/bin/env bash
# Installs the Barman Cloud plugin (pinned chart) next to the operator. Refuses if prerequisites fail.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
"$DBL_ROOT/scripts/check-plugin-prereqs.sh"
helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null 2>&1 || true
helm repo update cnpg >/dev/null
if ! helm show values cnpg/plugin-barman-cloud --version "$DBL_PLUGIN_CHART_VERSION" | grep -qE '^resources:'; then
  echo "REFUSING: plugin chart has no top-level resources: key" >&2; exit 1
fi
helm upgrade --install dbl-plugin-barman-cloud cnpg/plugin-barman-cloud \
  --kube-context "$DBL_CONTEXT" --namespace "$DBL_CNPG_NAMESPACE" \
  --version "$DBL_PLUGIN_CHART_VERSION" \
  --set resources.requests.cpu=50m --set resources.requests.memory=64Mi \
  --set resources.limits.cpu=200m --set resources.limits.memory=128Mi \
  --wait --timeout 4m
kd -n "$DBL_CNPG_NAMESPACE" get deploy
echo "--- ACTUAL plugin container resources ---"
kd -n "$DBL_CNPG_NAMESPACE" get pods -o json | jq -r '.items[] | .metadata.name as $p | .spec.containers[] | "\($p)/\(.name): \(.resources | tojson)"'
missing="$(kd -n "$DBL_CNPG_NAMESPACE" get pods -o json | jq '[.items[].spec.containers[] | select(.resources.limits.memory == null)] | length')"
if [ "$missing" != "0" ]; then echo "FAIL: $missing container(s) without a memory limit" >&2; exit 1; fi
