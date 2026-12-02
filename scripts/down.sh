#!/usr/bin/env bash
# Removes ONLY the dbl- kind cluster and local state. Shows a before/after diff of everything else.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"

clusters="$(kind get clusters 2>/dev/null || true)"
if ! grep -qx "$DBL_KIND_CLUSTER" <<<"$clusters"; then
  echo "nothing to remove: kind cluster $DBL_KIND_CLUSTER does not exist"
  rm -rf .dbl-state
  exit 0
fi

prev="$(kubectl config current-context 2>/dev/null || true)"
kubectl config use-context "$DBL_CONTEXT" >/dev/null
dbl_require_context

snap() { { kind get clusters | grep -vx "$DBL_KIND_CLUSTER" || true; echo "--containers--"; docker ps -a --format '{{.Names}}' | grep -v '^dbl-' || true; } | sort; }
snap > /tmp/dbl-before.txt

kind delete cluster --name "$DBL_KIND_CLUSTER"
rm -rf .dbl-state

if [ -n "$prev" ] && [ "$prev" != "$DBL_CONTEXT" ] && kubectl config get-contexts -o name | grep -qx "$prev"; then
  kubectl config use-context "$prev" >/dev/null
  echo "kube context restored to: $prev"
fi

snap > /tmp/dbl-after.txt
left="$(docker ps -a --format '{{.Names}}' | grep -E '^dbl-' || true)"
[ -z "$left" ] || { echo "WARNING: dbl- containers left: $left" >&2; exit 1; }
if diff /tmp/dbl-before.txt /tmp/dbl-after.txt; then
  echo "OK: dbl- removed, everything else unchanged (clusters + containers diff is empty)"
else
  echo "NOTE: something non-dbl changed during down (diff above); check whether it was you" >&2
fi
