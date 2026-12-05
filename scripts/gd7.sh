#!/usr/bin/env bash
# GD7: the lock pile-up (idle transaction, blocked migration, queued readers), then lock_timeout and idle_in_transaction_session_timeout.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
EV="$DBL_ROOT/evidence/gd7"; R="$EV/raw.json"
trap gd_cleanup EXIT
dbl_require_context
dbl_drill_preflight GD7 || exit 1
"$DBL_ROOT/scripts/require-prediction.sh" GD7-addendum || exit 1
mkdir -p "$EV"
dbl_pg_env rw
if ! "$GD_PY" scripts/gd7.py precheck; then echo "REFUSING: the role defaults are not the plain defaults, so this is not a first run (reset: ALTER ROLE $PGUSER RESET lock_timeout; ALTER ROLE $PGUSER RESET idle_in_transaction_session_timeout;)" >&2; exit 1; fi
rm -f "$R"
free -m > "$EV/free-before.txt"; head -3 "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
GD_LEDGER=gd7
gd_fresh_ledger gd7 || exit 1
sleep 5
echo "===== the drill ====="
"$GD_PY" scripts/gd7.py run "$EV" 2>&1 | tee "$EV/run.txt"; rc=${PIPESTATUS[0]}
sleep 3
"$DBL_ROOT/scripts/ledger-stop.sh" gd7
dbl_pg_env rw
"$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd7/ack.log --err .dbl-state/ledger-gd7/err.log --report "$EV/ledger-compare.json"; lc=$?
dbl_suspend_check "$mark"; sg=$?
free -m > "$EV/free-after.txt"
"$DBL_ROOT/scripts/check-healthy.sh"
if [ ! -s "$R" ] || [ ! -s "$EV/ledger-compare.json" ]; then echo "GD7 RESULT: INVALID (run exit $rc, no raw.json)"; exit 1; fi

isnum() { [[ "${1:-}" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; }
hit_range() { if isnum "$1"; then gd_hit "$1" "$2" "$3"; else echo MISS; fi; }
root_ok="$(jq -r '.phases.before.diagnosis.root_pid != null and .phases.before.diagnosis.root_app == "dbl-gd7-blocker"' "$R")"
b_same_max="$(jq -r '.phases.before.window.same.max_ms // "n/a"' "$R")"; b_same_to="$(jq -r '.phases.before.window.same.outcomes.statement_timeout // 0' "$R")"
b_oth_max="$(jq -r '.phases.before.window.other.max_ms // "n/a"' "$R")"; b_wait="$(jq -r '.phases.before.migration.waited_s // "n/a"' "$R")"
b_done="$(jq -r '.phases.before.migration_done_after_kill_s // "n/a"' "$R")"
a_set="$(jq -r '.phases.after.settings_seen_by_a_new_session | "lock_timeout=\(.lock_timeout) idle_in_transaction_session_timeout=\(.idle_in_transaction_session_timeout)"' "$R" 2>/dev/null || echo n/a)"
a_mig="$(jq -r '.phases.after.migration.result // "n/a"' "$R")"; a_wait="$(jq -r '.phases.after.migration.waited_s // "n/a"' "$R")"
a_blk="$(jq -r '.phases.after.blocker_after // "n/a"' "$R")"
a_same_max="$(jq -r '.phases.after.after_blocker.same.max_ms // "n/a"' "$R")"; a_same_to="$(jq -r '.phases.after.after_blocker.same.outcomes.statement_timeout // 0' "$R")"
a_oth_max="$(jq -r '.phases.after.after_blocker.other.max_ms // "n/a"' "$R")"
lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json")"; mg="$(jq -r '.max_gap_seconds' "$EV/ledger-compare.json")"
echo "---- SCORECARD vs scenarios/GD7.md and scenarios/GD7-addendum.md (written before the drill) ----"
echo "root blocker found with pg_stat_activity and pg_blocking_pids (idle in transaction, dbl-gd7-blocker): ${root_ok}: $([ "$root_ok" = true ] && echo HIT || echo MISS)"
echo "before: probes of gd7_orders pile up, max ${b_same_max} ms (capped at 8000), ${b_same_to} probe(s) hit the cap: $(if isnum "$b_same_max" && [ "$b_same_to" -ge 1 ] && [ "$b_same_max" -ge 7500 ]; then echo HIT; else echo MISS; fi)"
echo "before: probes of gd7_other stay under 250 ms, max ${b_oth_max}: $(hit_range "$b_oth_max" 0 250)"
echo "before: the migration waited about 12 s (10 to 14 s), got ${b_wait}: $(hit_range "$b_wait" 10 14); completed within 2 s after the blocker was ended, got ${b_done}: $(hit_range "$b_done" 0 2)"
echo "ledger unaffected: 0 lost and no gap above 1 s, got lost=${lost} max_gap=${mg}: $([ "$lost" = 0 ] && awk -v g="$mg" 'BEGIN{exit !(g+0 <= 1)}' && echo HIT || echo MISS)"
echo "after: a new session sees 3s and 10s, got '${a_set}': $([ "$a_set" = "lock_timeout=3s idle_in_transaction_session_timeout=10s" ] && echo HIT || echo MISS)"
echo "after: the migration fails by lock timeout after 2.5 to 4.5 s, got '${a_mig}' after ${a_wait} s: $(if grep -q 'lock timeout' <<<"$a_mig" && isnum "$a_wait" && awk -v w="$a_wait" 'BEGIN{exit !(w+0 >= 2.5 && w+0 <= 4.5)}'; then echo HIT; else echo MISS; fi)"
echo "after: the server ended the blocker with an idle-in-transaction message, got '${a_blk}': $(grep -qi 'idle-in-transaction' <<<"$a_blk" && echo HIT || echo MISS)"
echo "after: probes of gd7_orders never wait more than 4500 ms and none reaches the 8 s cap, got max ${a_same_max} ms and ${a_same_to} cap hit(s): $(if isnum "$a_same_max" && [ "$a_same_max" -le 4500 ] && [ "$a_same_to" -eq 0 ]; then echo HIT; else echo MISS; fi)"
echo "after: probes of gd7_other stay under 250 ms, max ${a_oth_max}: $(hit_range "$a_oth_max" 0 250)"
valid=0; if [ "$sg" -eq 0 ] && [ "$rc" -eq 0 ] && [ "$root_ok" = true ] && [ "$lc" -le 1 ]; then valid=1; fi
jq -n --slurpfile r "$R" --argjson valid "$valid" --argjson led "$(jq -c '{acked_count, lost_acked_count, gap_count, max_gap_seconds}' "$EV/ledger-compare.json")" \
  '{gd:"GD7", valid:($valid==1), phases:$r[0].phases, ledger:$led}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD7 RESULT: VALID RUN"; exit 0; fi
echo "GD7 RESULT: INVALID (suspend_guard=$sg run_exit=$rc root_ok=$root_ok ledger_exit=$lc)"; exit 1
