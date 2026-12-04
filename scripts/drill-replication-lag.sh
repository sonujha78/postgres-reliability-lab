#!/usr/bin/env bash
# Fires DblPostgresReplicationLag for real: pause WAL replay on a replica while the primary keeps taking writes.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_drill_preflight ALERTS || exit 1
ALERT=DblPostgresReplicationLag
EV="$DBL_ROOT/evidence/phase-4"
victim="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/instanceRole=replica -o name | head -1 | cut -d/ -f2)"
if [ -z "$victim" ]; then echo "REFUSING: no replica found" >&2; exit 1; fi
psql_in() { kd -n "$DBL_NAMESPACE" exec "$victim" -c postgres -- psql -U postgres -Atqc "$1"; }
paused=""; NOISE=""
# shellcheck disable=SC2329  # invoked indirectly, via trap cleanup EXIT
cleanup() {
  if [ -n "$NOISE" ]; then pkill -P "$NOISE" 2>/dev/null; kill "$NOISE" 2>/dev/null; fi
  if [ -n "$paused" ]; then psql_in 'select pg_wal_replay_resume()' >/dev/null 2>&1; fi
  dbl_pg_env rw; psql -qc 'drop table if exists dbl_lag_noise' >/dev/null 2>&1
}
trap cleanup EXIT

dbl_pg_env rw
psql -qc 'create table if not exists dbl_lag_noise(i int)' || exit 1
t0="$(date +%s)"; fault_utc="$(dbl_now_utc)"
echo "FAULT $fault_utc: pause WAL replay on $victim while the primary takes writes"
psql_in 'select pg_wal_replay_pause()' >/dev/null && paused=1
st="$(psql_in 'select pg_get_wal_replay_pause_state()' | tr -d '[:space:]')"
echo "replay pause state: $st"
if [ "$st" != "paused" ]; then echo "FAIL: replay did not pause" >&2; exit 1; fi
( while true; do psql -qc "insert into dbl_lag_noise select generate_series(1,5000)" >/dev/null 2>&1; sleep 1; done ) &
NOISE=$!

w=2; maxlag=0
for _ in $(seq 1 28); do
  "${AMCTL[@]}" wait "$ALERT" firing 15 --save "$EV/fired-$ALERT.json"; w=$?
  lag="$("$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/promq.py" "cnpg_pg_replication_lag{pod=\"$victim\"}" --keys pod --max 1 | awk '/ = /{print $NF}' | tail -1)"
  echo "$(date -u +%H:%M:%SZ) lag(${victim})=${lag:-?} s"
  maxlag="$(awk -v a="${lag:-0}" -v b="$maxlag" 'BEGIN{print (a+0>b+0)?a:b}')"
  if [ "$w" -eq 0 ]; then break; fi
done
fired_s=$(( $(date +%s) - t0 ))
recv="$(jq -r '.[0].receivers[0].name // "none"' "$EV/fired-$ALERT.json" 2>/dev/null || echo none)"
echo "fired after ~${fired_s} s, routed to: $recv"

echo "RESTORE $(dbl_now_utc): resume replay, stop the writes"
t1="$(date +%s)"
psql_in 'select pg_wal_replay_resume()' >/dev/null && paused=""
pkill -P "$NOISE" 2>/dev/null; kill "$NOISE" 2>/dev/null; NOISE=""
dbl_wait_healthy 120; h=$?
"${AMCTL[@]}" wait "$ALERT" gone 300; g=$?
res_s=$(( $(date +%s) - t1 ))
jq -n --arg alert "$ALERT" --arg fault "$fault_utc" --arg victim "$victim" --arg recv "$recv" --argjson maxlag "$maxlag" \
  --argjson fired "$fired_s" --argjson res "$res_s" --argjson w "$w" --argjson h "$h" --argjson g "$g" \
  '{alert:$alert, fault_utc:$fault, victim:$victim, fired:($w==0), fired_after_seconds:$fired, max_lag_seen_seconds:$maxlag,
    routed_to:$recv, healthy_again:($h==0), resolved:($g==0), resolved_after_resume_seconds:$res}' > "$EV/drill-$ALERT.json"
cat "$EV/drill-$ALERT.json"
if [ "$w" -eq 0 ] && [ "$recv" = "dbl-ticket" ] && [ "$h" -eq 0 ] && [ "$g" -eq 0 ]; then echo "DRILL RESULT: PASS"; exit 0; fi
echo "DRILL RESULT: FAIL"; exit 1
