# shellcheck shell=bash
# Common helpers. Source this from scripts (do not run it).
# Deliberately NO 'set -e/-u/-o pipefail' here: a sourced file must not change
# the caller's error-handling mode. Each script sets its own mode.
DBL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
. "$DBL_ROOT/versions.env"

dbl_now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Refuses (exit 1) unless the CURRENT kube context is the lab context.
# Uses 'exit' on purpose so a caller running with 'set +e' still stops.
# Only for scripts, never source it into an interactive shell.
dbl_require_context() {
  local cur
  cur="$(kubectl config current-context 2>/dev/null || true)"
  if [ "$cur" != "$DBL_CONTEXT" ]; then
    echo "REFUSING: kube context is '${cur:-<none>}', expected '$DBL_CONTEXT'" >&2
    exit 1
  fi
}

# kubectl pinned to the lab context explicitly (second layer of safety)
kd() { kubectl --context "$DBL_CONTEXT" "$@"; }
