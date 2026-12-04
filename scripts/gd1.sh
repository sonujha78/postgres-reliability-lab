#!/usr/bin/env bash
# GD1: the primary dies mid-write (ledger + pgbench write load, pod deleted with no grace period).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
trap gd_cleanup EXIT
dbl_drill_preflight GD1 || exit 1
gd_gate_tools || exit 1
EV="$DBL_ROOT/evidence/gd1"; mkdir -p "$EV"
free -m > "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
old="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
tl0="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.timelineID}')"
kubectl cnpg status "$DBL_PG_CLUSTER" -n "$DBL_NAMESPACE" --context "$DBL_CONTEXT" > "$EV/cnpg-status-before.txt" 2>&1
GD_LEDGER=gd1
gd_fresh_ledger gd1 || exit 1
GD_STOPFILE="$EV/pgbench.stop"
dbl_pg_env rw
"$PGB" -i -s 2 -q > "$EV/pgbench-init.txt" 2>&1 || { echo "FAIL: pgbench init"; exit 1; }
rm -f "$EV/pgbench.log" "$EV/primary-poll.txt"
gd_pgbench_start "$EV/pgbench.log" "$GD_STOPFILE"
gd_poller_start "$EV/primary-poll.txt"
echo "load running; primary before: $old (timeline $tl0)"
sleep 15

fault_utc="$(date -u +%Y-%m-%dT%H:%M:%S.%6NZ)"; fault_epoch="$(date +%s)"
echo "FAULT $fault_utc: delete the primary $old with grace period 0"
kd -n "$DBL_NAMESPACE" delete pod "$old" --grace-period=0 --force --wait=false 2>&1 | grep -v Warning

: > "$EV/alerts-during.txt"
newp=""; streak=0; first_ok=""; healthy=""
for _ in $(seq 1 60); do
  cur="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)"
  echo "$(date -u +%H:%M:%S)Z $("${AMCTL[@]}" alerts 2>/dev/null | tr '\n' ' ' | cut -c1-220)" >> "$EV/alerts-during.txt"
  if [ -n "$cur" ] && [ "$cur" != "$old" ] && "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then
    streak=$((streak + 1)); [ -n "$first_ok" ] || first_ok="$(date +%s)"
  else
    streak=0; first_ok=""
  fi
  if [ "$streak" -ge 3 ]; then healthy=1; newp="$cur"; break; fi
  sleep 4
done
heal_s=$(( ${first_ok:-$(date +%s)} - fault_epoch ))
echo "new primary: ${newp:-NONE}; cluster healthy (3/3, 2 streaming) about ${heal_s} s after the fault: ${healthy:-NO}"
sleep 15
gd_pgbench_stop; gd_poller_stop
"$DBL_ROOT/scripts/ledger-stop.sh" gd1
dbl_pg_env rw
"$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd1/ack.log --err .dbl-state/ledger-gd1/err.log --report "$EV/ledger-compare.json"; lc=$?
"$GD_PY" scripts/gd_analyze.py .dbl-state/ledger-gd1/ack.log .dbl-state/ledger-gd1/err.log "$fault_utc" "$EV/primary-poll.txt" "$old" "$EV/analysis.json" >/dev/null; ac=$?
dbl_suspend_check "$mark"; sg=$?
tl1="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.timelineID}')"
role="$(kd -n "$DBL_NAMESPACE" get pod "$old" -o jsonpath='{.metadata.labels.cnpg\.io/instanceRole}' 2>/dev/null)"
kubectl cnpg status "$DBL_PG_CLUSTER" -n "$DBL_NAMESPACE" --context "$DBL_CONTEXT" > "$EV/cnpg-status-after.txt" 2>&1
kd -n "$DBL_NAMESPACE" logs "$old" -c postgres --since=20m 2>/dev/null | grep -iE 'rewind|demot|standby mode|promot' | head -8 | cut -c1-220 > "$EV/old-primary-log-lines.txt"
free -m > "$EV/free-after.txt"
echo "old primary $old: role now '${role:-?}', timeline $tl0 -> $tl1, log lines about rewind/standby: $(wc -l < "$EV/old-primary-log-lines.txt")"
echo "pgbench: $(grep -c 'tps' "$EV/pgbench.log") finished runs, $(grep -ciE 'error|aborted|FATAL' "$EV/pgbench.log") lines with errors or aborts (client side, not counted as lost writes)"
echo "alerts seen while the drill ran:"; grep -o 'Dbl[A-Za-z]*' "$EV/alerts-during.txt" | sort | uniq -c

if [ "$ac" -ne 0 ] || [ ! -s "$EV/analysis.json" ]; then echo "GD1 RESULT: INVALID (analysis failed)"; exit 1; fi
gap="$(jq -r '.write_gap_seconds' "$EV/analysis.json")"; lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json")"
echo "---- SCORECARD vs scenarios/GD1.md (written before the fault) ----"
echo "new primary dblcluster-2 predicted, got ${newp:-none}: $([ "$newp" = "dblcluster-2" ] && echo HIT || echo MISS)"
echo "write gap 10 to 25 s predicted, got ${gap} s: $(gd_hit "$gap" 10 25); target 30 s or less: $(gd_hit "$gap" 0 30)"
echo "lost acknowledged writes 0 to 20 predicted, got ${lost}: $(gd_hit "$lost" 0 20)"
echo "old primary rejoins as a replica without manual action within about 120 s predicted, got role '${role:-?}', healthy after ${heal_s} s: $([ "$role" = "replica" ] && [ "$heal_s" -le 120 ] && echo HIT || echo MISS)"
valid=0; if [ "$sg" -eq 0 ] && [ -n "$newp" ] && [ -n "$healthy" ] && [ "$lc" -le 1 ]; then valid=1; fi
jq -n --argjson a "$(cat "$EV/analysis.json")" --argjson c "$(jq -c '{acked_count, lost_acked_count, gap_count, max_gap_seconds}' "$EV/ledger-compare.json")" \
  --arg old "$old" --arg newp "${newp:-}" --arg role "${role:-}" --argjson heal "$heal_s" --argjson tl0 "${tl0:-0}" --argjson tl1 "${tl1:-0}" --argjson valid "$valid" \
  '{gd:"GD1", valid:($valid==1), old_primary:$old, new_primary:$newp, old_primary_role_after:$role, healthy_after_fault_seconds:$heal, timeline_before:$tl0, timeline_after:$tl1, analysis:$a, ledger:$c}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD1 RESULT: VALID RUN (numbers are measurements, not a pass/fail of the targets)"; exit 0; fi
echo "GD1 RESULT: INVALID (suspend_guard=$sg newp=${newp:-none} healthy=${healthy:-no} ledger_exit=$lc)"; exit 1
