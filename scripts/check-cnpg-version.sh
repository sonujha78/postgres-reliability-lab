#!/usr/bin/env bash
# Gate: running operator image tag must equal the kubectl-cnpg version (and what we expect).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
expect="${DBL_EXPECT_CNPG:-$DBL_KUBECTL_CNPG_VERSION}"
img="$(kd -n "$DBL_CNPG_NAMESPACE" get deploy -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
tag="${img##*:}"; tag="${tag%%@*}"
client="$(kubectl cnpg version 2>/dev/null | grep -oE 'Version:[0-9.]+' | head -1 | cut -d: -f2 || true)"
echo "operator image: $img"
echo "operator tag=$tag | kubectl-cnpg client=$client | expected=$expect"
if [ "$tag" = "$expect" ] && [ "$client" = "$expect" ]; then echo "version gate: PASS"; else echo "version gate: REFUSE (mismatch)" >&2; exit 1; fi
