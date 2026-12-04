#!/usr/bin/env bash
# Fires DblPostgresInstanceDown for real: cordon a replica's node and delete the replica pod, so it stays Pending.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_drill_preflight ALERTS || exit 1
ALERT=DblPostgresInstanceDown
EV="$DBL_ROOT/evidence/phase-4"
victim="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/instanceRole=replica -o name | head -1 | cut -d/ -f2)"
node="$(kd -n "$DBL_NAMESPACE" get pod "$victim" -o jsonpath='{.spec.nodeName}' 2>/dev/null)"
if [ -z "$victim" ] || [ -z "$node" ]; then echo "REFUSING: no replica found" >&2; exit 1; fi
cordoned=""
trap '[ -z "$cordoned" ] || kd uncordon "$node" >/dev/null 2>&1' EXIT

t0="$(date +%s)"; fault_utc="$(dbl_now_utc)"
echo "FAULT $fault_utc: cordon $node and delete replica $victim"
kd cordon "$node" >/dev/null && cordoned=1
kd -n "$DBL_NAMESPACE" delete pod "$victim" --wait=false >/dev/null
sleep 15
echo "replica $victim phase 15 s after the fault: $(kd -n "$DBL_NAMESPACE" get pod "$victim" -o jsonpath='{.status.phase}' 2>/dev/null || echo none)"
"${AMCTL[@]}" wait "$ALERT" firing 420 --save "$EV/fired-$ALERT.json"; w=$?
fired_s=$(( $(date +%s) - t0 ))
recv="$(jq -r '.[0].receivers[0].name // "none"' "$EV/fired-$ALERT.json" 2>/dev/null || echo none)"
echo "fired after ~${fired_s} s (poll granularity 5 s), routed to: $recv"

echo "RESTORE $(dbl_now_utc): uncordon $node"
kd uncordon "$node" >/dev/null && cordoned=""
t1="$(date +%s)"
dbl_wait_healthy 300; h=$?
rec_s=$(( $(date +%s) - t1 ))
echo "cluster healthy again after ${rec_s} s: $([ "$h" -eq 0 ] && echo yes || echo NO)"
"${AMCTL[@]}" wait "$ALERT" gone 300; g=$?
res_s=$(( $(date +%s) - t1 ))

jq -n --arg alert "$ALERT" --arg fault "$fault_utc" --arg victim "$victim" --arg node "$node" --arg recv "$recv" \
  --argjson fired "$fired_s" --argjson rec "$rec_s" --argjson res "$res_s" --argjson w "$w" --argjson h "$h" --argjson g "$g" \
  '{alert:$alert, fault_utc:$fault, victim:$victim, node:$node, fired:($w==0), fired_after_seconds:$fired, routed_to:$recv,
    healthy_again:($h==0), healthy_after_restore_seconds:$rec, resolved:($g==0), resolved_after_restore_seconds:$res}' > "$EV/drill-$ALERT.json"
cat "$EV/drill-$ALERT.json"
if [ "$w" -eq 0 ] && [ "$recv" = "dbl-page" ] && [ "$h" -eq 0 ] && [ "$g" -eq 0 ]; then echo "DRILL RESULT: PASS"; exit 0; fi
echo "DRILL RESULT: FAIL"; exit 1
