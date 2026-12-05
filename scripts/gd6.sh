#!/usr/bin/env bash
# GD6: the connection storm. 400 clients against max_connections 100, direct versus through the pooler, plus the near-limit alert.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
EV="$DBL_ROOT/evidence/gd6"; HOLD_N=85; EXPECT_MAXCONN="${DBL_EXPECT_MAXCONN:-100}"
CAN_PID=""; HOLD_PID=""
# shellcheck disable=SC2329  # invoked indirectly, via trap
gd6_cleanup() {
  if [ -n "$HOLD_PID" ]; then kill "$HOLD_PID" 2>/dev/null; fi
  if [ -n "$CAN_PID" ]; then touch "$EV/canary.stop"; kill "$CAN_PID" 2>/dev/null; fi
  gd_cleanup
}
trap gd6_cleanup EXIT
dbl_require_context
dbl_drill_preflight GD6 || exit 1
"$DBL_ROOT/scripts/require-prediction.sh" GD6-addendum || exit 1
gd_gate_tools || exit 1
pgb_help="$("$PGB" --help 2>&1)"
if ! grep -q -- '--select-only' <<<"$pgb_help"; then echo "REFUSING: pgbench has no --select-only" >&2; exit 1; fi
mkdir -p "$EV"
dbl_pg_env rw
mc="$(psql -Atqc 'show max_connections')"
if [ "$mc" != "$EXPECT_MAXCONN" ]; then echo "REFUSING: max_connections is '$mc', this drill expects $EXPECT_MAXCONN" >&2; exit 1; fi
pm="$(kd -n "$DBL_NAMESPACE" get pooler dblcluster-pooler-rw -o jsonpath='{.spec.pgbouncer.poolMode}')"
if [ "$pm" != "transaction" ]; then echo "REFUSING: the pooler mode is '$pm', expected transaction" >&2; exit 1; fi
np="$(kd -n "$DBL_NAMESPACE" get pods -o json | jq '[.items[] | select(.metadata.name|startswith("dblcluster-pooler-rw")) | select(.status.phase=="Running")] | length')"
if [ "$np" != "2" ]; then echo "REFUSING: $np pooler pods running, expected 2" >&2; exit 1; fi
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
free -m > "$EV/free-before.txt"; head -3 "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
restarts() { kd -n "$DBL_NAMESPACE" get pods -o json | jq '[.items[] | select(.metadata.name|test("^dblcluster-[0-9]+$")) | .status.containerStatuses[] | select(.name=="postgres") | .restartCount] | add'; }
r0="$(restarts)"
"$PGB" -i -s 2 -q > "$EV/pgbench-init.txt" 2>&1 || { echo "FAIL: pgbench init"; exit 1; }
base_back="$(psql -Atqc "select count(*) from pg_stat_activity where backend_type='client backend'")"
echo "primary $primary, max_connections $mc, pooler mode $pm, client backends at rest: $base_back, postgres restarts so far: $r0"

canary_start() {
  rm -f "$EV/canary.stop"; echo "0 0" > "$1"
  (
    ok=0; fail=0
    while [ ! -f "$EV/canary.stop" ]; do
      if ( dbl_pg_env rw; PGCONNECT_TIMEOUT=2 psql -Atqc 'select 1' >/dev/null 2>&1 ); then ok=$((ok + 1)); else fail=$((fail + 1)); fi
      echo "$ok $fail" > "$1"; sleep 0.5
    done
  ) &
  CAN_PID=$!
}
canary_stop() {
  touch "$EV/canary.stop"; wait "$CAN_PID" 2>/dev/null; CAN_PID=""; rm -f "$EV/canary.stop"
  local ok fail; read -r ok fail < "$1"
  echo "fresh-connection canary on the DIRECT endpoint during the $2 storm: $ok succeeded, $fail failed"
}

echo "== A: calm baseline, 20 clients direct, 20 s =="
( dbl_pg_env rw; "$GD_PY" scripts/storm.py 20 20 "$EV/calm-direct.json" )

echo "== B: ConnectionsNearLimit: hold ${HOLD_N} idle connections (threshold 0.8, default, not a drill value) =="
( dbl_pg_env rw; exec "$GD_PY" scripts/hold_conns.py "$HOLD_N" 420 ) > "$EV/hold.txt" 2>&1 &
HOLD_PID=$!
sleep 12; cat "$EV/hold.txt"
opened="$(grep -oE 'OPENED [0-9]+' "$EV/hold.txt" | awk '{print $2}')"
# shellcheck disable=SC2016  # PromQL, not shell
RATIO_Q='sum by (pod) (cnpg_backends_total{namespace="dbl-data"}) / on(pod) max by (pod) (cnpg_pg_settings_setting{namespace="dbl-data",name="max_connections"})'
fire_h=""; echo "elapsed_s,primary_backends_over_max,alerts" > "$EV/hold-samples.csv"; t_h="$(date +%s)"
while [ $(( $(date +%s) - t_h )) -lt 420 ]; do
  el=$(( $(date +%s) - t_h ))
  rr="$("$GD_PY" scripts/promq.py "$RATIO_Q" --keys pod --max 6 2>/dev/null | awk -v p="\"$primary\"" 'index($0,p){print $NF}' | tail -1)"
  al="$("${AMCTL[@]}" alerts 2>/dev/null | grep -o 'Dbl[A-Za-z]*' | sort -u | tr '\n' ' ')"
  echo "$el,${rr:-?},$al" >> "$EV/hold-samples.csv"
  echo "  t=${el}s primary backends/max=${rr:-?} alerts: ${al:-none}"
  if [ -z "$fire_h" ] && grep -q DblPostgresConnectionsNearLimit <<<"$al"; then
    fire_h="$el"; "${AMCTL[@]}" wait DblPostgresConnectionsNearLimit firing 5 --save "$EV/fired-DblPostgresConnectionsNearLimit.json" >/dev/null 2>&1
    echo "ALERT DblPostgresConnectionsNearLimit visible after ${fire_h} s"
  fi
  if [ -n "$fire_h" ] && [ "$el" -ge $(( fire_h + 30 )) ]; then break; fi
  sleep 15
done
kill "$HOLD_PID" 2>/dev/null; HOLD_PID=""
t_g="$(date +%s)"
"${AMCTL[@]}" wait DblPostgresConnectionsNearLimit gone 420; gh=$?
gone_h=$(( $(date +%s) - t_g )); echo "alert gone: exit $gh, ${gone_h} s after the connections were released"
recv_h="$(jq -r '.[0].receivers[0].name // "none"' "$EV/fired-DblPostgresConnectionsNearLimit.json" 2>/dev/null || echo none)"
sleep 10

run_storm() {  # label mode(rw|pool)
  local label="$1" mode="$2"
  canary_start "$EV/canary-$label.txt"
  ( dbl_pg_env "$mode"; timeout 90 "$PGB" -n -S -c 400 -j 4 -T 20 > "$EV/pgbench-$label.txt" 2>&1; echo "exit=$?" >> "$EV/pgbench-$label.txt" )
  echo "pgbench $label: $(tail -1 "$EV/pgbench-$label.txt"); lines:"; grep -E 'error|tps|failed|aborted|FATAL' "$EV/pgbench-$label.txt" | sort | uniq -c | sort -rn | head -4 | cut -c1-200
  ( dbl_pg_env "$mode"; "$GD_PY" scripts/storm.py 400 30 "$EV/storm-$label.json" )
  canary_stop "$EV/canary-$label.txt" "$label"
}
echo "== C: 400 clients DIRECT (port 25010) =="; run_storm direct rw
sleep 20
echo "== D: 400 clients through the POOLER (port 25012) =="; run_storm pooled pool
sleep 5
r1="$(restarts)"
memk="$("$GD_PY" scripts/promq.py "max_over_time(container_memory_working_set_bytes{namespace=\"dbl-data\",pod=\"$primary\",container=\"postgres\"}[25m]) / 1048576" --keys pod --max 2 2>/dev/null | awk '/ = /{print int($NF)}' | sort -n | tail -1)"
dbl_suspend_check "$mark"; sg=$?
free -m > "$EV/free-after.txt"
echo "postgres restarts: before $r0, after $r1; primary container memory peak in the last 25 min: ${memk:-?} MiB of 512"
"$DBL_ROOT/scripts/check-healthy.sh"

dj="$EV/storm-direct.json"; pj="$EV/storm-pooled.json"; cj="$EV/calm-direct.json"
if [ ! -s "$dj" ] || [ ! -s "$pj" ] || [ ! -s "$cj" ]; then echo "GD6 RESULT: INVALID (a storm result file is missing)"; exit 1; fi
d_conn="$(jq -r '.connected' "$dj")"; d_fail="$(jq -r '.connect_failed' "$dj")"; d_tmc="$(jq -r '[.errors | to_entries[] | select(.key|test("too_many_clients")) | .value] | add // 0' "$dj")"; d_tot="$(jq -r '.error_total' "$dj")"
p_conn="$(jq -r '.connected' "$pj")"; p_err="$(jq -r '.error_total' "$pj")"
calm95="$(jq -r '.latency_ms.p95' "$cj")"; d95="$(jq -r '.latency_ms.p95' "$dj")"; p95="$(jq -r '.latency_ms.p95' "$pj")"
rate() { awk '{ if ($1+$2 > 0) printf "%.0f", 100*$1/($1+$2); else print "0" }' "$1"; }
cd_rate="$(rate "$EV/canary-direct.txt")"; cp_rate="$(rate "$EV/canary-pooled.txt")"
pgd_rc="$(sed -n 's/^exit=//p' "$EV/pgbench-direct.txt" | tail -1)"; pgp_rc="$(sed -n 's/^exit=//p' "$EV/pgbench-pooled.txt" | tail -1)"
pgd_tps="$(grep -c 'tps =' "$EV/pgbench-direct.txt")"; pgp_tps="$(grep -c 'tps =' "$EV/pgbench-pooled.txt")"
echo "---- SCORECARD vs scenarios/GD6.md and scenarios/GD6-addendum.md (written before the fault) ----"
echo "pgbench direct aborts at startup (exit 1, no tps line): got exit ${pgd_rc:-?}, tps lines ${pgd_tps}: $([ "${pgd_rc:-0}" != "0" ] && [ "$pgd_tps" = "0" ] && echo HIT || echo MISS)"
echo "pgbench pooled runs (exit 0, a tps line): got exit ${pgp_rc:-?}, tps lines ${pgp_tps}: $([ "${pgp_rc:-1}" = "0" ] && [ "${pgp_tps:-0}" -ge 1 ] && echo HIT || echo MISS)"
echo "storm direct: 85 to 97 clients connect, got ${d_conn}: $(gd_hit "$d_conn" 85 97)"
echo "storm direct: at least 300 of 400 fail, got ${d_fail}: $([ "$d_fail" -ge 300 ] && echo HIT || echo MISS)"
echo "storm direct: most failures are 'too many clients', got ${d_tmc} of ${d_tot}: $([ "$d_tot" -gt 0 ] && [ $(( d_tmc * 2 )) -gt "$d_tot" ] && echo HIT || echo MISS)"
echo "storm pooled: 400 of 400 connect and 0 errors (measurement-sheet target), got ${p_conn} connected, ${p_err} errors: $([ "$p_conn" = "400" ] && [ "$p_err" = "0" ] && echo HIT || echo MISS)"
echo "pooled p95 (${p95} ms) higher than the calm direct p95 (${calm95} ms), direct storm p95 ${d95} ms: $(awk -v a="$p95" -v b="$calm95" 'BEGIN{exit !(a+0 > b+0)}' && echo HIT || echo MISS)"
echo "canary success on the direct endpoint: during the direct storm at most 20 percent, got ${cd_rate}: $([ "$cd_rate" -le 20 ] && echo HIT || echo MISS); during the pooled storm at least 95 percent, got ${cp_rate}: $([ "$cp_rate" -ge 95 ] && echo HIT || echo MISS)"
echo "postgres restart counters unchanged (${r0} -> ${r1}): $([ "$r0" = "$r1" ] && echo HIT || echo MISS)"
echo "ConnectionsNearLimit visible 150 to 300 s after ${opened:-?} idle connections were open, got ${fire_h:-never}: $([ -n "$fire_h" ] && gd_hit "$fire_h" 150 300 || echo MISS); routed to dbl-ticket, got ${recv_h}: $([ "$recv_h" = "dbl-ticket" ] && echo HIT || echo MISS); gone within 300 s of release, got ${gone_h}: $(gd_hit "$gone_h" 0 300)"
valid=0; if [ "$sg" -eq 0 ] && [ "${opened:-0}" -ge 80 ] && [ -n "$fire_h" ] && [ "$gh" -eq 0 ]; then valid=1; fi
jq -n --slurpfile c "$cj" --slurpfile d "$dj" --slurpfile p "$pj" --arg fire "${fire_h:-}" --argjson gone "$gone_h" --arg recv "$recv_h" --argjson opened "${opened:-0}" \
  --argjson r0 "${r0:-0}" --argjson r1 "${r1:-0}" --arg mem "${memk:-}" --argjson valid "$valid" --arg pgd "${pgd_rc:-}" --arg pgp "${pgp_rc:-}" \
  --arg cd "$(cat "$EV/canary-direct.txt")" --arg cp "$(cat "$EV/canary-pooled.txt")" \
  '{gd:"GD6", valid:($valid==1), hold:{idle_connections_opened:$opened, alert_visible_after_seconds:$fire, routed_to:$recv, gone_seconds_after_release:$gone},
    pgbench_exit_direct:$pgd, pgbench_exit_pooled:$pgp, canary_direct_storm_ok_fail:$cd, canary_pooled_storm_ok_fail:$cp,
    postgres_restarts_before:$r0, postgres_restarts_after:$r1, primary_memory_peak_mib:$mem, calm_direct:$c[0], storm_direct:$d[0], storm_pooled:$p[0]}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD6 RESULT: VALID RUN"; exit 0; fi
echo "GD6 RESULT: INVALID (suspend_guard=$sg opened=${opened:-0} alert=${fire_h:-none} gone=$gh)"; exit 1
