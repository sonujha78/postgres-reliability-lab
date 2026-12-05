# shellcheck shell=bash
# Helpers for the game-day scripts. Sourced, never executed; sets no shell options.
GD_PY="$DBL_ROOT/.venv/bin/python"
PGB="${DBL_PGBENCH:-pgbench}"

gd_gate_tools() {
  local f bad=0 h
  if ! command -v "$PGB" >/dev/null 2>&1; then echo "REFUSING: $PGB not found" >&2; return 1; fi
  echo "pgbench: $("$PGB" --version)"
  h="$("$PGB" --help 2>&1)"
  for f in -i -s -T -c -j -n -q -R; do
    if ! grep -qE "^ +${f}," <<<"$h"; then echo "REFUSING: pgbench --help does not list $f" >&2; bad=1; fi
  done
  return "$bad"
}

gd_fresh_ledger() {
  rm -rf "$DBL_ROOT/.dbl-state/ledger-$1" "$DBL_ROOT/.dbl-state/ledger-$1.pid" "$DBL_ROOT/.dbl-state/ledger-$1.stdout"
  dbl_pg_env rw
  "$GD_PY" "$DBL_ROOT/ledger/ledger.py" --init >/dev/null || return 1
  psql -qc 'TRUNCATE ledger' || return 1
  "$DBL_ROOT/scripts/ledger-start.sh" "$1"
}

gd_pgbench_start() {  # logfile stopfile; extra pgbench arguments in GD_PGB_ARGS
  local pgargs
  read -r -a pgargs <<<"${GD_PGB_ARGS:--c 4 -j 2 -T 10}"
  rm -f "$2"
  (
    dbl_pg_env rw
    while [ ! -f "$2" ]; do
      {
        echo "--- run start $(date -u +%H:%M:%S)"
        "$PGB" -n "${pgargs[@]}" 2>&1 | grep -E 'tps|failed|aborted|error|FATAL|latency average'
        echo "--- run end $(date -u +%H:%M:%S)"
      } >> "$1"
      sleep 1
    done
  ) &
  GD_PGB=$!
}
gd_pgbench_stop() { touch "$GD_STOPFILE"; wait "$GD_PGB" 2>/dev/null; }

gd_poller_start() {  # outfile: one line per second, epoch + currentPrimary|targetPrimary|phase
  (
    while true; do
      echo "$(date +%s.%N) $(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}|{.status.targetPrimary}|{.status.phase}' 2>/dev/null)" >> "$1"
      sleep 1
    done
  ) &
  GD_POLL=$!
}
gd_poller_stop() { kill "$GD_POLL" 2>/dev/null; wait "$GD_POLL" 2>/dev/null; }

gd_cleanup() {
  if [ -n "${GD_STOPFILE:-}" ]; then touch "$GD_STOPFILE"; fi
  if [ -n "${GD_POLL:-}" ]; then kill "$GD_POLL" 2>/dev/null; fi
  if [ -n "${GD_LEDGER:-}" ] && [ -f "$DBL_ROOT/.dbl-state/ledger-$GD_LEDGER.pid" ]; then "$DBL_ROOT/scripts/ledger-stop.sh" "$GD_LEDGER" >/dev/null 2>&1; fi
}

gd_hit() {  # value low high
  if awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN{exit !(v+0 >= lo+0 && v+0 <= hi+0)}'; then echo HIT; else echo MISS; fi
}
