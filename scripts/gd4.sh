#!/usr/bin/env bash
# GD4: the backup store disappears. The object store is stopped (scaled to 0, its data volume is kept) while writes continue.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
DOWN_SECS="${DBL_GD4_DOWN_SECS:-900}"; MIN_FREE_GB="${DBL_MIN_FREE_GB:-10}"; RATE="${DBL_GD4_RATE:-300}"; MAX_READY=60
STORE_DOWN=""
# shellcheck disable=SC2329  # invoked indirectly, via trap
gd4_cleanup() {
  if [ -n "$STORE_DOWN" ]; then kubectl --context "$DBL_CONTEXT" -n dbl-objstore scale deploy/dbl-objstore --replicas=1 >/dev/null 2>&1; fi
  gd_cleanup
}
trap gd4_cleanup EXIT
dbl_require_context
free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }
fg="$(free_gb)"
if [ "$fg" -lt "$MIN_FREE_GB" ]; then echo "REFUSING: only ${fg} GB free on the host disk, need ${MIN_FREE_GB} GB (an unarchived WAL backlog grows on a volume whose size is not enforced)" >&2; exit 1; fi
dbl_drill_preflight GD4 || exit 1
gd_gate_tools || exit 1
EV="$DBL_ROOT/evidence/gd4"; mkdir -p "$EV"
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
psql_p() { kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc "$1"; }
SAMPLE_SQL="select (select count(*) from pg_ls_archive_statusdir() where name like '%.ready')||'|'||(select round(coalesce(sum(size),0)/1048576)::int from pg_ls_waldir())||'|'||(select failed_count from pg_stat_archiver)"
s0="$(psql_p "$SAMPLE_SQL" 2>&1)"
if ! grep -qE '^[0-9]+\|[0-9]+\|[0-9]+$' <<<"$s0"; then echo "REFUSING: the sampling query does not work here: $s0" >&2; exit 1; fi
echo "sampling query works: ready|wal_MB|failed = $s0"
wals_in_bucket() { "$DBL_ROOT/scripts/objstore-ls.sh" "$DBL_PG_CLUSTER/" 2>/dev/null | grep -c 'wals/'; }
bucket_ok() { [ $(( $2 - $1 )) -ge "$3" ]; }  # before after expected_minimum_new_objects

free -m > "$EV/free-before.txt"; echo "host free ${fg} GB; $(head -2 "$EV/free-before.txt" | tail -1)"
mark="$(dbl_suspend_mark)"
kubectl cnpg status "$DBL_PG_CLUSTER" -n "$DBL_NAMESPACE" --context "$DBL_CONTEXT" > "$EV/cnpg-status-before.txt" 2>&1
wals_before="$(wals_in_bucket)"
GD_LEDGER=gd4
gd_fresh_ledger gd4 || exit 1
GD_STOPFILE="$EV/pgbench.stop"; GD_PGB_ARGS="-c 4 -j 2 -T 10 -R $RATE"
dbl_pg_env rw
"$PGB" -i -s 2 -q > "$EV/pgbench-init.txt" 2>&1 || { echo "FAIL: pgbench init"; exit 1; }
rm -f "$EV/pgbench.log"
gd_pgbench_start "$EV/pgbench.log" "$GD_STOPFILE"
echo "load: ledger + pgbench at ${RATE} tps; baseline for 60 s"
sleep 60
b="$(psql_p "$SAMPLE_SQL")"; echo "baseline ready|wal_MB|failed = $b (bucket WAL objects: $wals_before)"

t0="$(date +%s)"; fault_utc="$(dbl_now_utc)"
echo "FAULT $fault_utc: object store scaled to 0 for ${DOWN_SECS} s"
kd -n dbl-objstore scale deploy/dbl-objstore --replicas=0 && STORE_DOWN=1
echo "elapsed_s,ready,wal_mb,failed,alerts" > "$EV/samples.csv"
fire_s=""; aborted=""; peak=0; first_ready=""
last=""
while [ $(( $(date +%s) - t0 )) -lt "$DOWN_SECS" ]; do
  el=$(( $(date +%s) - t0 ))
  smp="$(psql_p "$SAMPLE_SQL" 2>/dev/null)"; IFS='|' read -r rdy wmb fld <<<"$smp"
  al="$("${AMCTL[@]}" alerts 2>/dev/null | grep -o 'Dbl[A-Za-z]*' | sort -u | tr '\n' ' ')"
  echo "$el,${rdy:-?},${wmb:-?},${fld:-?},${al}" >> "$EV/samples.csv"
  if [ -n "${rdy:-}" ]; then last="$rdy"; [ -n "$first_ready" ] || first_ready="$rdy"; [ "$rdy" -gt "$peak" ] && peak="$rdy"; fi
  if [ -z "$fire_s" ] && grep -q DblPostgresWalArchivingFailing <<<"$al"; then
    fire_s="$el"; "${AMCTL[@]}" wait DblPostgresWalArchivingFailing firing 5 --save "$EV/fired-DblPostgresWalArchivingFailing.json" >/dev/null 2>&1
    echo "ALERT DblPostgresWalArchivingFailing visible after ${fire_s} s"
  fi
  if [ $((el % 60)) -lt 16 ]; then echo "  t=${el}s ready=${rdy:-?} wal=${wmb:-?}MB failed=${fld:-?} alerts: ${al:-none} | host free $(free_gb) GB"; fi
  if [ "${rdy:-0}" -ge "$MAX_READY" ] || [ "$(free_gb)" -lt 8 ]; then aborted="safety limit at ${el} s (ready=${rdy:-?}, host free $(free_gb) GB)"; echo "SAFETY STOP: $aborted"; break; fi
  sleep 15
done
down_s=$(( $(date +%s) - t0 ))
echo "RESTORE $(dbl_now_utc): object store back after ${down_s} s"
t1="$(date +%s)"
kd -n dbl-objstore scale deploy/dbl-objstore --replicas=1 && STORE_DOWN=""
kd -n dbl-objstore rollout status deploy/dbl-objstore --timeout=180s
back_s=$(( $(date +%s) - t1 ))
caught=""; catch_s=""
for _ in $(seq 1 60); do
  smp="$(psql_p "$SAMPLE_SQL" 2>/dev/null)"; IFS='|' read -r rdy wmb fld <<<"$smp"
  echo "$(( $(date +%s) - t0 )),${rdy:-?},${wmb:-?},${fld:-?},catchup" >> "$EV/samples.csv"
  if [ "${rdy:-9}" = "0" ]; then caught=1; catch_s=$(( $(date +%s) - t1 )); break; fi
  sleep 10
done
echo "archive caught up by itself: ${caught:-NO}, ${catch_s:-?} s after the store was started again"
"${AMCTL[@]}" wait DblPostgresWalArchivingFailing gone 420; gone=$?
gone_s=$(( $(date +%s) - t1 ))
echo "alert gone: exit $gone, ${gone_s} s after the restore"

sleep 5
gd_pgbench_stop
"$DBL_ROOT/scripts/ledger-stop.sh" gd4
dbl_pg_env rw
"$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd4/ack.log --err .dbl-state/ledger-gd4/err.log --report "$EV/ledger-compare.json"; lc=$?
dbl_suspend_check "$mark"; sg=$?
for _ in 1 2; do psql_p 'select pg_switch_wal()' >/dev/null; done; sleep 20
wals_after="$(wals_in_bucket)"
new_objs=$(( wals_after - wals_before ))
echo "WAL objects in the bucket: before $wals_before, after $wals_after (+${new_objs}); unarchived peak was ${peak}"
bucket_ok "$wals_before" "$wals_after" $(( peak > 1 ? peak - 1 : 0 )); bo=$?
bucket_ok "$wals_before" "$wals_after" $(( peak + 1000 )); bn=$?
echo "bucket check with the real expectation: exit $bo (0 = every unarchived segment reached the bucket); with an impossible expectation: exit $bn (must be 1)"
kubectl cnpg status "$DBL_PG_CLUSTER" -n "$DBL_NAMESPACE" --context "$DBL_CONTEXT" > "$EV/cnpg-status-after.txt" 2>&1
grep -E 'Working WAL archiving|WALs waiting|Last Archived WAL|Last Failed WAL' "$EV/cnpg-status-after.txt"
free -m > "$EV/free-after.txt"; echo "host free after: $(free_gb) GB"
"$DBL_ROOT/scripts/check-healthy.sh"

mins="$(awk -v d="$down_s" 'BEGIN{printf "%.2f", d/60}')"
rate="$(awk -v a="${first_ready:-0}" -v b="${last:-0}" -v m="$mins" 'BEGIN{printf "%.2f", (b-a)/m}')"
w_first="$(awk -F, 'NR==2{print $3}' "$EV/samples.csv")"; w_last="$(grep -v catchup "$EV/samples.csv" | tail -1 | cut -d, -f3)"
mbmin="$(awk -v a="${w_first:-0}" -v b="${w_last:-0}" -v m="$mins" 'BEGIN{printf "%.1f", (b-a)/m}')"
left_min="$(awk -v w="${w_last:-0}" -v r="$mbmin" 'BEGIN{if (r>0) printf "%.0f", (2048-w)/r; else print "n/a"}')"
errs="$(jq -r '.error_stages // [] | length' "$EV/ledger-compare.json" 2>/dev/null)"; lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json")"; gaps="$(jq -r '.gap_count' "$EV/ledger-compare.json")"
echo "---- SCORECARD vs scenarios/GD4.md (written before the fault) ----"
echo "database keeps serving, no write errors: lost=${lost}, gaps over 1 s=${gaps}, error kinds=${errs}: $([ "$lost" = 0 ] && [ "$gaps" = 0 ] && [ "$errs" = 0 ] && echo HIT || echo MISS)"
echo "unarchived WAL piles up on the primary: ready went ${first_ready:-?} -> ${last:-?} (peak ${peak}): $([ "${peak:-0}" -ge 3 ] && echo HIT || echo MISS)"
echo "'a few segments per minute' read as 2 to 10, got ${rate}/min at ${RATE} tps (the throttle was my choice for safety): $(gd_hit "$rate" 2 10)"
echo "WAL archiving alert within 5 min (300 s): ${fire_s:-never} s: $([ -n "$fire_s" ] && gd_hit "$fire_s" 0 300 || echo MISS)"
echo "pg_wal grows ${mbmin} MB/min; a 2 Gi claim would be full in about ${left_min} min if it were enforced"
echo "archive catches up by itself, 'a few minutes' read as at most 5 min: ${catch_s:-never} s: $([ -n "$catch_s" ] && gd_hit "$catch_s" 0 300 || echo MISS)"
valid=0; if [ "$sg" -eq 0 ] && [ -n "$caught" ] && [ "$lc" -le 1 ] && [ "$bn" -eq 1 ] && [ -n "$fire_s" ]; then valid=1; fi
jq -n --arg fault "$fault_utc" --argjson down "$down_s" --argjson back "$back_s" --arg fire "${fire_s:-}" --arg catch "${catch_s:-}" --argjson gone "$gone_s" \
  --argjson peak "$peak" --argjson rate "$rate" --argjson mbmin "$mbmin" --arg aborted "${aborted:-}" --argjson tps "$RATE" --argjson bo "$bo" --argjson bn "$bn" \
  --argjson new "$new_objs" --argjson valid "$valid" --argjson c "$(jq -c '{acked_count, lost_acked_count, gap_count, max_gap_seconds}' "$EV/ledger-compare.json")" \
  '{gd:"GD4", valid:($valid==1), fault_utc:$fault, store_down_seconds:$down, store_back_ready_seconds:$back, alert_visible_after_seconds:$fire, unarchived_peak_segments:$peak,
    segments_per_minute:$rate, pg_wal_mb_per_minute:$mbmin, pgbench_tps_limit:$tps, catchup_seconds_after_restore:$catch, alert_gone_seconds_after_restore:$gone,
    safety_stop:$aborted, bucket_new_wal_objects:$new, bucket_check_exit:$bo, bucket_negative_check_exit:$bn, ledger:$c}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD4 RESULT: VALID RUN"; exit 0; fi
echo "GD4 RESULT: INVALID (suspend_guard=$sg caught=${caught:-no} ledger_exit=$lc bucket_negative=$bn alert=${fire_s:-none})"; exit 1
