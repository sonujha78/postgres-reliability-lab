#!/usr/bin/env bash
# NodePort services so the host ledger follows the primary without a per-pod port-forward.
# The selector is COPIED from the operator's own -rw / -ro services, not typed by hand.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT"
dbl_require_context

mk_np() {  # name, source service, nodePort
  kd -n "$DBL_NAMESPACE" get svc "$2" -o json | jq --arg n "$1" --arg ns "$DBL_NAMESPACE" --argjson np "$3" \
    '{apiVersion:"v1",kind:"Service",metadata:{name:$n,namespace:$ns},spec:{type:"NodePort",selector:.spec.selector,ports:[{name:"postgres",port:5432,targetPort:5432,nodePort:$np}]}}' \
    | kd apply -f -
}
mk_np dbl-pg-rw-np "${DBL_PG_CLUSTER}-rw" 30910
mk_np dbl-pg-ro-np "${DBL_PG_CLUSTER}-ro" 30911
kd -n "$DBL_NAMESPACE" get svc dbl-pg-rw-np dbl-pg-ro-np -o custom-columns=NAME:.metadata.name,SELECTOR:.spec.selector,NODEPORT:.spec.ports[0].nodePort
