# shellcheck shell=bash
# Helpers for drill scripts. Sourced, never executed; sets no shell options of its own.
AMCTL=("$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/amctl.py")

# Refuses unless: right context, prediction committed AND pushed, host kept awake, cluster healthy,
# all alert rules loaded and inactive, and no alert already active.
dbl_drill_preflight() {
  dbl_require_context
  "$DBL_ROOT/scripts/require-prediction.sh" "$1" || return 1
  if ! systemd-inhibit --list --no-pager 2>/dev/null | grep -q 'dbl-lab'; then echo "REFUSING: no sleep inhibitor named dbl-lab" >&2; return 1; fi
  "$DBL_ROOT/scripts/check-healthy.sh" || { echo "REFUSING: cluster is not healthy" >&2; return 1; }
  "$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/promrules.py" dbl-postgres 6 inactive >/dev/null || { echo "REFUSING: alert rules are not all loaded and inactive" >&2; return 1; }
  local n
  n="$("${AMCTL[@]}" count)" || { echo "REFUSING: cannot read Alertmanager" >&2; return 1; }
  if [ "$n" != "0" ]; then echo "REFUSING: $n alert(s) already active" >&2; return 1; fi
}

dbl_wait_healthy() {  # seconds
  local i=0
  while [ "$i" -lt "$1" ]; do
    if "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then return 0; fi
    i=$((i + 5)); sleep 5
  done
  return 1
}

# Suspend guard: the inhibitor is not trusted, the counter is. Use: m=$(dbl_suspend_mark) ... dbl_suspend_check "$m"
dbl_suspend_mark() { "$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/suspend_guard.py" now; }
dbl_suspend_check() { "$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/suspend_guard.py" check "$1"; }
