#!/usr/bin/env bash
# Creates the PgBouncer pooler and a NodePort service for it (selector copied from the operator's own service).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
has_field() { local t; t="$(kubectl --context "$DBL_CONTEXT" explain "$1" 2>/dev/null)"; grep -qE "^  $2[[:space:]]+<" <<<"$t"; }
for pair in "pooler.spec:cluster" "pooler.spec:instances" "pooler.spec:type" "pooler.spec:pgbouncer" "pooler.spec:template" \
            "pooler.spec.pgbouncer:poolMode" "pooler.spec.pgbouncer:parameters" "pooler.spec.cluster:name"; do
  has_field "${pair%%:*}" "${pair##*:}" || { echo "REFUSING: CRD has no field ${pair##*:} under ${pair%%:*}" >&2; exit 1; }
done
echo "schema gate: all Pooler fields exist in the CRD"
"$DBL_ROOT/scripts/check-healthy.sh" || exit 1
kd apply -f k8s/pooler.yaml || exit 1

ok=""
for _ in $(seq 1 36); do
  n="$(kd -n "$DBL_NAMESPACE" get pods -o json | jq '[.items[] | select(.metadata.name|startswith("dblcluster-pooler-rw")) | select(.status.phase=="Running") | select(all(.status.containerStatuses[]?; .ready))] | length')"
  if [ "$n" = "2" ]; then ok=1; break; fi
  sleep 5
done
kd -n "$DBL_NAMESPACE" get pods -o wide | grep -E 'NAME|pooler'
[ -n "$ok" ] || { echo "FAIL: 2 pooler pods are not Ready"; kd -n "$DBL_NAMESPACE" get pooler; exit 1; }
echo "--- ACTUAL resources of the pooler containers ---"
kd -n "$DBL_NAMESPACE" get pods -o json | jq -r '.items[] | select(.metadata.name|startswith("dblcluster-pooler-rw")) | .metadata.name as $p | ((.spec.initContainers // []) + .spec.containers)[] | "\($p)/\(.name): limits=\(.resources.limits|tojson)"'
miss="$(kd -n "$DBL_NAMESPACE" get pods -o json | jq '[.items[] | select(.metadata.name|startswith("dblcluster-pooler-rw")) | ((.spec.initContainers // []) + .spec.containers)[] | select(.resources.limits.memory == null)] | length')"
[ "$miss" = "0" ] || { echo "FAIL: $miss pooler container(s) without a memory limit"; exit 1; }

kd -n "$DBL_NAMESPACE" get svc dblcluster-pooler-rw >/dev/null 2>&1 || { echo "FAIL: no service named dblcluster-pooler-rw"; kd -n "$DBL_NAMESPACE" get svc; exit 1; }
kd -n "$DBL_NAMESPACE" get svc dblcluster-pooler-rw -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"dbl-pg-pool-np",namespace:"dbl-data"},spec:{type:"NodePort",selector:.spec.selector,ports:[{name:"pgbouncer",port:5432,targetPort:5432,nodePort:30912}]}}' | kd apply -f - || exit 1
kd -n "$DBL_NAMESPACE" get svc dbl-pg-pool-np -o custom-columns=NAME:.metadata.name,SELECTOR:.spec.selector,NODEPORT:.spec.ports[0].nodePort
echo "--- pgbouncer version inside the pooler pod ---"
pod="$(kd -n "$DBL_NAMESPACE" get pods -o name | grep pooler-rw | head -1 | cut -d/ -f2)"
kd -n "$DBL_NAMESPACE" exec "$pod" -- pgbouncer --version 2>&1 | head -2
