#!/usr/bin/env bash
# Creates the app credentials (random, gitignored) and the 3-instance CNPG cluster.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"
dbl_require_context

kd create namespace "$DBL_NAMESPACE" --dry-run=client -o yaml | kd apply -f -
mkdir -p .dbl-state && chmod 700 .dbl-state
if [ ! -f .dbl-state/app.env ]; then
  ( umask 077
    printf 'username=dbl_app\npassword=%s\n' "$(openssl rand -hex 16)" > .dbl-state/app.env )
fi
kd -n "$DBL_NAMESPACE" create secret generic dbl-app-creds \
  --type=kubernetes.io/basic-auth --from-env-file=.dbl-state/app.env \
  --dry-run=client -o yaml | kd apply -f -

kd apply -f k8s/cluster.yaml

ready=""
for _ in $(seq 1 54); do
  ready="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.readyInstances}' 2>/dev/null || true)"
  kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" --no-headers 2>&1 | tail -1
  [ "$ready" = "3" ] && break
  sleep 10
done
[ "$ready" = "3" ] || { echo "cluster not ready (readyInstances='$ready') after 9 min" >&2; exit 1; }
