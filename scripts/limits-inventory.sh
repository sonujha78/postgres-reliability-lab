#!/usr/bin/env bash
# Gate: no container (init or regular) in any dbl- namespace lacks a memory limit. Exit 0 = none, 1 = some (listed).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
n=0
for ns in dbl-data dbl-objstore dbl-cnpg-system dbl-cert-manager dbl-monitoring; do
  out="$(kd -n "$ns" get pods -o json | jq -r --arg ns "$ns" '.items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed") | .metadata.name as $p | ((.spec.initContainers // [] | map(.kind="init")) + (.spec.containers | map(.kind="main")))[] | select(.resources.limits.memory == null) | "\($ns) \($p) \(.kind) \(.name)"')"
  if [ -n "$out" ]; then echo "$out"; n=$((n + $(wc -l <<<"$out"))); fi
done
if [ "$n" -eq 0 ]; then echo "INVENTORY PASS: every container in every dbl- namespace has a memory limit"; exit 0; fi
echo "INVENTORY FAIL: $n container(s) without a memory limit"; exit 1
