#!/usr/bin/env bash
# Installs the CloudNativePG operator, pinned chart version, into the lab cluster only.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"
dbl_require_context

helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null 2>&1 || true
helm repo update cnpg >/dev/null

# do not guess the values key: refuse unless the chart really has a top-level 'resources:'
if ! helm show values cnpg/cloudnative-pg --version "$DBL_CNPG_CHART_VERSION" | grep -q '^resources:'; then
  echo "REFUSING: chart $DBL_CNPG_CHART_VERSION has no top-level 'resources:' value, check helm show values" >&2
  exit 1
fi

helm upgrade --install dbl-cnpg cnpg/cloudnative-pg \
  --kube-context "$DBL_CONTEXT" --namespace "$DBL_CNPG_NAMESPACE" --create-namespace \
  --version "$DBL_CNPG_CHART_VERSION" \
  --set resources.requests.cpu=100m --set resources.requests.memory=128Mi \
  --set resources.limits.cpu=500m --set resources.limits.memory=512Mi \
  --wait --timeout 4m

kd -n "$DBL_CNPG_NAMESPACE" wait --for=condition=Available deploy --all --timeout=180s
