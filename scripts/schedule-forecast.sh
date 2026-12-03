#!/usr/bin/env bash
# Needs a held sleep inhibitor named dbl-lab: the forecast assumes the host stays awake.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
if ! systemd-inhibit --list --no-pager 2>/dev/null | grep -q 'dbl-lab'; then
  echo "REFUSING: no sleep inhibitor named dbl-lab is held; a forecast needs the host to stay awake" >&2
  exit 1
fi
export DBL_CTX="$DBL_CONTEXT" DBL_NS="$DBL_NAMESPACE" DBL_ROOT
exec "$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/schedule_forecast.py"
