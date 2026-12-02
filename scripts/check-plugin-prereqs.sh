#!/usr/bin/env bash
# Gate before installing the Barman Cloud plugin: operator >= 1.26 and a working cert-manager.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
reasons=()

img="$(kd -n "$DBL_CNPG_NAMESPACE" get deploy -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || true)"
tag="${img##*:}"
if [ -z "$tag" ] || [ "$(printf '%s\n%s\n' 1.26 "$tag" | sort -V | head -1)" != "1.26" ]; then reasons+=("operator tag '${tag:-?}' is not >= 1.26"); fi

if ! kd get crd certificates.cert-manager.io >/dev/null 2>&1; then
  reasons+=("cert-manager CRD certificates.cert-manager.io is missing")
else
  n="$(kd -n "$DBL_CERTMANAGER_NAMESPACE" get deploy --no-headers 2>/dev/null | wc -l)"
  [ "$n" -eq 3 ] || reasons+=("expected 3 cert-manager deployments, found $n")
  kd -n "$DBL_CERTMANAGER_NAMESPACE" wait --for=condition=Available deploy --all --timeout=5s >/dev/null 2>&1 || reasons+=("a cert-manager deployment is not Available")
  # readiness of the cert-manager API through its webhook (server-side validation only, creates nothing)
  printf 'apiVersion: cert-manager.io/v1\nkind: Issuer\nmetadata:\n  name: dbl-readiness-probe\n  namespace: %s\nspec:\n  selfSigned: {}\n' "$DBL_CNPG_NAMESPACE" \
    | kd apply --dry-run=server -f - >/dev/null 2>&1 || reasons+=("cert-manager webhook rejected a trivial Issuer")
fi

if [ "${#reasons[@]}" -eq 0 ]; then echo "PREREQS PASS: operator $tag, cert-manager API ready"; exit 0; fi
echo "PREREQS FAIL: ${reasons[*]}"; exit 1
