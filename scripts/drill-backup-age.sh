#!/usr/bin/env bash
# Fires DblPostgresBackupTooOld on purpose with a LOWERED threshold (same expression, same routing), then restores the default.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_drill_preflight BACKUPAGE || exit 1
ALERT=DblPostgresBackupTooOld
EV="$DBL_ROOT/evidence/phase-4"
DRILL_AGE=600
changed=""
trap '[ -z "$changed" ] || "$DBL_ROOT/scripts/apply-rules.sh" >/dev/null 2>&1' EXIT

age="$("$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/promq.py" 'time() - max(barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="dbl-data"})' --max 1 | awk '/ = /{print int($NF)}' | tail -1)"
echo "age of the last backup now: ${age:-?} s; drill threshold: ${DRILL_AGE} s"
if [ -z "$age" ] || [ "$age" -le "$DRILL_AGE" ]; then echo "REFUSING: the backup is not older than the drill threshold, nothing would fire" >&2; exit 1; fi

t0="$(date +%s)"; fault_utc="$(dbl_now_utc)"
echo "FAULT $fault_utc: backup-age threshold lowered to ${DRILL_AGE} s (DRILL, same expression)"
"$DBL_ROOT/scripts/apply-rules.sh" "$DRILL_AGE" || exit 1
changed=1
"${AMCTL[@]}" wait "$ALERT" firing 720 --save "$EV/fired-$ALERT.json"; w=$?
fired_s=$(( $(date +%s) - t0 ))
recv="$(jq -r '.[0].receivers[0].name // "none"' "$EV/fired-$ALERT.json" 2>/dev/null || echo none)"
echo "fired after ~${fired_s} s, routed to: $recv"

echo "RESTORE $(dbl_now_utc): default threshold back"
t1="$(date +%s)"
"$DBL_ROOT/scripts/apply-rules.sh" && changed=""
thr="$(kd -n "$DBL_MON_NAMESPACE" get prometheusrule dbl-postgres-alerts -o jsonpath='{.metadata.annotations.dbl/thresholds}')"
echo "thresholds annotation now: $thr"
"${AMCTL[@]}" wait "$ALERT" gone 420; g=$?
res_s=$(( $(date +%s) - t1 ))
jq -n --arg alert "$ALERT" --arg fault "$fault_utc" --arg recv "$recv" --arg thr "$thr" --argjson drill "$DRILL_AGE" --argjson age "$age" \
  --argjson fired "$fired_s" --argjson res "$res_s" --argjson w "$w" --argjson g "$g" \
  '{alert:$alert, fault_utc:$fault, drill_threshold_seconds:$drill, backup_age_at_start_seconds:$age, fired:($w==0), fired_after_seconds:$fired,
    routed_to:$recv, thresholds_after_restore:$thr, resolved:($g==0), resolved_after_restore_seconds:$res}' > "$EV/drill-$ALERT.json"
cat "$EV/drill-$ALERT.json"
if [ "$w" -eq 0 ] && [ "$recv" = "dbl-ticket" ] && [ "$g" -eq 0 ] && [ "$thr" = "backup_age_s=93600,disk_ratio=0.85" ]; then echo "DRILL RESULT: PASS"; exit 0; fi
echo "DRILL RESULT: FAIL"; exit 1
