#!/usr/bin/env bash
# Applies the alert rules. Usage: apply-rules.sh [BACKUP_AGE_SECONDS=93600] [DISK_RATIO=0.85]
# Any non-default value is a DRILL threshold and is announced loudly.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
AGE="${1:-93600}"; RATIO="${2:-0.85}"
case "$AGE" in ''|*[!0-9]*) echo "REFUSING: backup age must be whole seconds" >&2; exit 1 ;; esac
if ! awk -v r="$RATIO" 'BEGIN{exit !(r+0 > 0 && r+0 <= 1)}'; then echo "REFUSING: disk ratio must be in (0,1]" >&2; exit 1; fi

has_field() { local t; t="$(kubectl --context "$DBL_CONTEXT" explain "$1" 2>/dev/null)"; grep -qE "^  $2[[:space:]]+<" <<<"$t"; }
for pair in "prometheusrule.spec:groups" "prometheusrule.spec.groups:name" "prometheusrule.spec.groups:rules" \
            "prometheusrule.spec.groups.rules:alert" "prometheusrule.spec.groups.rules:expr" "prometheusrule.spec.groups.rules:for" \
            "prometheusrule.spec.groups.rules:labels" "prometheusrule.spec.groups.rules:annotations"; do
  has_field "${pair%%:*}" "${pair##*:}" || { echo "REFUSING: CRD has no field ${pair##*:} under ${pair%%:*}" >&2; exit 1; }
done
echo "schema gate: all PrometheusRule fields exist in the CRD"

if [ "$AGE" != "93600" ] || [ "$RATIO" != "0.85" ]; then
  echo "NOTE: DRILL THRESHOLDS in effect: backup age ${AGE}s (default 93600 = 26 h), disk ratio ${RATIO} (default 0.85)"
fi
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
sed -e "s/__BACKUP_AGE_SEC__/$AGE/" -e "s/__DISK_RATIO__/$RATIO/" k8s/prometheusrule.yaml.tmpl > "$tmp"
kubectl --context "$DBL_CONTEXT" apply -f "$tmp" || exit 1
kubectl --context "$DBL_CONTEXT" -n "$DBL_MON_NAMESPACE" annotate prometheusrule dbl-postgres-alerts --overwrite \
  "dbl/thresholds=backup_age_s=${AGE},disk_ratio=${RATIO}" >/dev/null
