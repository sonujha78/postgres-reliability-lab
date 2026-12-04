#!/usr/bin/env bash
# Usage: dashboard-cm.sh apply NAME KEY FILE | delete NAME. The Grafana sidecar loads ConfigMaps labelled grafana_dashboard=1.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
case "${1:-}" in
  apply)
    kd -n "$DBL_MON_NAMESPACE" create configmap "$2" --from-file="$3=$4" --dry-run=client -o yaml \
      | kd label --local -f - grafana_dashboard=1 -o yaml \
      | kd -n "$DBL_MON_NAMESPACE" apply -f - ;;
  delete) kd -n "$DBL_MON_NAMESPACE" delete configmap "$2" --ignore-not-found ;;
  *) echo "usage: dashboard-cm.sh apply NAME KEY FILE | delete NAME" >&2; exit 2 ;;
esac
