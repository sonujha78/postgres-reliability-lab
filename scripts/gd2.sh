#!/usr/bin/env bash
# GD2: planned maintenance. Drain (scoped to the database pods) the node of the primary, then a controlled switchover.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
NODE=""
trap 'gd_cleanup; if [ -n "$NODE" ]; then kubectl --context "$DBL_CONTEXT" uncordon "$NODE" >/dev/null 2>&1; fi' EXIT
dbl_drill_preflight GD2 || exit 1
gd_gate_tools || exit 1
drain_help="$(kubectl drain --help 2>&1)"
for f in --pod-selector --ignore-daemonsets --delete-emptydir-data --timeout; do
  if ! grep -q -- "$f" <<<"$drain_help"; then echo "REFUSING: kubectl drain has no $f" >&2; exit 1; fi
done
promote_help="$(kubectl cnpg promote --help 2>&1)"
head -6 <<<"$promote_help"
if ! grep -qi 'promote' <<<"$promote_help"; then echo "REFUSING: no kubectl cnpg promote" >&2; exit 1; fi
EV="$DBL_ROOT/evidence/gd2"; mkdir -p "$EV"
free -m > "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
promote() { kubectl cnpg promote "$DBL_PG_CLUSTER" "$1" -n "$DBL_NAMESPACE" --context "$DBL_CONTEXT"; }
cur_primary() { kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}'; }
primary="$(cur_primary)"
NODE_P="$(kd -n "$DBL_NAMESPACE" get pod "$primary" -o jsonpath='{.spec.nodeName}')"
case "$NODE_P" in
  *control-plane)
    echo "SETUP (not measured): the primary sits on the control-plane node; moving it to a replica on a worker first"
    w="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/instanceRole=replica -o json | jq -r '[.items[] | select(.spec.nodeName | endswith("control-plane") | not)][0].metadata.name')"
    promote "$w" || exit 1
    for _ in $(seq 1 40); do if [ "$(cur_primary)" = "$w" ] && "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then break; fi; sleep 5; done
    primary="$(cur_primary)"; NODE_P="$(kd -n "$DBL_NAMESPACE" get pod "$primary" -o jsonpath='{.spec.nodeName}')" ;;
esac
"$DBL_ROOT/scripts/check-healthy.sh" || { echo "FAIL: not healthy after setup"; exit 1; }
target="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/instanceRole=replica -o name | head -1 | cut -d/ -f2)"
echo "primary $primary on node $NODE_P; switchover target $target"
kd -n "$DBL_NAMESPACE" get pdb -o custom-columns=NAME:.metadata.name,MIN:.spec.minAvailable,ALLOWED:.status.disruptionsAllowed | tee "$EV/pdb-before.txt"

GD_LEDGER=gd2
gd_fresh_ledger gd2 || exit 1
GD_STOPFILE="$EV/pgbench.stop"
dbl_pg_env rw
"$PGB" -i -s 2 -q > "$EV/pgbench-init.txt" 2>&1 || { echo "FAIL: pgbench init"; exit 1; }
rm -f "$EV/pgbench.log" "$EV/primary-poll.txt" "$EV/drain.txt"
gd_pgbench_start "$EV/pgbench.log" "$GD_STOPFILE"
gd_poller_start "$EV/primary-poll.txt"
sleep 12

NODE="$NODE_P"
echo "DRAIN $(dbl_now_utc): node $NODE, only the database pods (selector cnpg.io/cluster=$DBL_PG_CLUSTER)"
kubectl --context "$DBL_CONTEXT" drain "$NODE" --ignore-daemonsets --delete-emptydir-data --pod-selector="cnpg.io/cluster=$DBL_PG_CLUSTER" --timeout=300s > "$EV/drain.txt" 2>&1 &
DRAIN=$!
blocked=0
for _ in $(seq 1 45); do if grep -qiE 'cannot evict|would violate' "$EV/drain.txt"; then blocked=1; break; fi; sleep 1; done
echo "PDB blocked the eviction of the primary while it was primary: $blocked"
kd -n "$DBL_NAMESPACE" get pdb -o custom-columns=NAME:.metadata.name,MIN:.spec.minAvailable,ALLOWED:.status.disruptionsAllowed | tee "$EV/pdb-during-drain.txt"
echo "primary after 45 s of drain: $(cur_primary) (still $primary expected)"

sw_utc="$(date -u +%Y-%m-%dT%H:%M:%S.%6NZ)"; sw_epoch="$(date +%s)"
echo "SWITCHOVER $sw_utc: promote $target"
promote "$target"; prc=$?
echo "promote command exit: $prc"
newp=""
for _ in $(seq 1 90); do if [ "$(cur_primary)" = "$target" ]; then newp="$target"; break; fi; sleep 1; done
sw_s=$(( $(date +%s) - sw_epoch )); echo "primary is now ${newp:-NOT $target} about ${sw_s} s after the command"

: > "$EV/alerts-during.txt"
for _ in $(seq 1 60); do
  echo "$(date -u +%H:%M:%S)Z $("${AMCTL[@]}" alerts 2>/dev/null | tr '\n' ' ' | cut -c1-220)" >> "$EV/alerts-during.txt"
  if ! kill -0 "$DRAIN" 2>/dev/null; then break; fi
  sleep 4
done
wait "$DRAIN"; drc=$?
echo "drain finished, exit $drc; last drain lines:"; tail -4 "$EV/drain.txt" | cut -c1-200
echo "database pods while the node is still cordoned:"; kd -n "$DBL_NAMESPACE" get pods --no-headers | grep -E '^dblcluster-[0-9]' | awk '{print "  ", $1, $2, $3}'
echo "UNCORDON $(dbl_now_utc)"
kubectl --context "$DBL_CONTEXT" uncordon "$NODE" && NODE=""
healthy=""; streak=0
for _ in $(seq 1 90); do
  if "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then streak=$((streak + 1)); else streak=0; fi
  if [ "$streak" -ge 3 ]; then healthy=1; break; fi
  sleep 5
done
echo "cluster healthy again after uncordon: ${healthy:-NO}"
sleep 8
gd_pgbench_stop; gd_poller_stop
"$DBL_ROOT/scripts/ledger-stop.sh" gd2
dbl_pg_env rw
"$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd2/ack.log --err .dbl-state/ledger-gd2/err.log --report "$EV/ledger-compare.json"; lc=$?
"$GD_PY" scripts/gd_analyze.py .dbl-state/ledger-gd2/ack.log .dbl-state/ledger-gd2/err.log "$sw_utc" "$EV/primary-poll.txt" "$primary" "$EV/analysis.json" >/dev/null; ac=$?
dbl_suspend_check "$mark"; sg=$?
free -m > "$EV/free-after.txt"
echo "alerts seen while the drill ran:"; grep -o 'Dbl[A-Za-z]*' "$EV/alerts-during.txt" | sort | uniq -c

if [ "$ac" -ne 0 ] || [ ! -s "$EV/analysis.json" ]; then echo "GD2 RESULT: INVALID (analysis failed)"; exit 1; fi
gap="$(jq -r '.write_gap_seconds' "$EV/analysis.json")"; lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json")"
g1="$(jq -r '.analysis.write_gap_seconds // "n/a"' "$DBL_ROOT/evidence/gd1/result.json" 2>/dev/null)"
echo "---- SCORECARD vs scenarios/GD2.md (written before the drill) ----"
echo "write gap 2 to 8 s predicted, got ${gap} s: $(gd_hit "$gap" 2 8)"
echo "zero lost acknowledged writes predicted, got ${lost}: $(gd_hit "$lost" 0 0)"
echo "planned move faster and cleaner than the crash (GD1 gap ${g1} s, GD2 gap ${gap} s): $(if [ "$g1" != "n/a" ] && awk -v a="$gap" -v b="$g1" 'BEGIN{exit !(a+0 < b+0)}'; then echo HIT; else echo MISS; fi)"
echo "PDB blocks eviction of the primary until the switchover: $([ "$blocked" -eq 1 ] && echo HIT || echo MISS)"
valid=0; if [ "$sg" -eq 0 ] && [ "$prc" -eq 0 ] && [ -n "$newp" ] && [ -n "$healthy" ] && [ "$lc" -le 1 ]; then valid=1; fi
jq -n --argjson a "$(cat "$EV/analysis.json")" --argjson c "$(jq -c '{acked_count, lost_acked_count, gap_count, max_gap_seconds}' "$EV/ledger-compare.json")" \
  --arg old "$primary" --arg newp "${newp:-}" --argjson blocked "$blocked" --argjson sw "$sw_s" --argjson drc "$drc" --argjson valid "$valid" \
  '{gd:"GD2", valid:($valid==1), old_primary:$old, new_primary:$newp, pdb_blocked_primary_eviction:($blocked==1), switchover_command_to_new_primary_seconds:$sw, drain_exit:$drc, analysis:$a, ledger:$c}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD2 RESULT: VALID RUN"; exit 0; fi
echo "GD2 RESULT: INVALID (suspend_guard=$sg promote=$prc newp=${newp:-none} healthy=${healthy:-no} ledger_exit=$lc)"; exit 1
