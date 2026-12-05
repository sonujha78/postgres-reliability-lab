#!/usr/bin/env bash
# GD5: disk pressure. Resize attempt, fill with junk until the proxy disk alert fires (DRILL threshold), then the cleanup path.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
RATIO="${DBL_GD5_RATIO:-0.40}"; MIN_FREE_GB="${DBL_MIN_FREE_GB:-14}"; FLOOR_GB=12; CAP=0.60; BATCH_ROWS=100000; MAX_SECS=1500; HOLD_SECS=480
EV="$DBL_ROOT/evidence/gd5"
JUNK=""; RULES_CHANGED=""
# shellcheck disable=SC2329  # invoked indirectly, via trap
gd5_cleanup() {
  if [ -n "$JUNK" ]; then ( dbl_pg_env rw; psql -qc 'drop table if exists dbl_junk' >/dev/null 2>&1 ); fi
  if [ -n "$RULES_CHANGED" ]; then "$DBL_ROOT/scripts/apply-rules.sh" >/dev/null 2>&1; fi
  gd_cleanup
}
trap gd5_cleanup EXIT
dbl_require_context
free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }
fg="$(free_gb)"
if [ "$fg" -lt "$MIN_FREE_GB" ]; then echo "REFUSING: only ${fg} GB free on the host disk, need ${MIN_FREE_GB} GB (a junk fill is replicated to three instances and archived, on a host disk shared with other projects)" >&2; exit 1; fi
dbl_drill_preflight GD5 || exit 1
"$DBL_ROOT/scripts/require-prediction.sh" GD5-addendum2 || exit 1
mkdir -p "$EV"
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
psql_p() { kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc "$1"; }
# shellcheck disable=SC2016  # $1 belongs to Prometheus label_replace
RATIO_Q='(sum by (pod) (cnpg_pg_database_size_bytes{namespace="dbl-data"}) + max by (pod) (cnpg_collector_pg_wal{namespace="dbl-data",value="size"})) / on(pod) label_replace(max by (persistentvolumeclaim) (kube_persistentvolumeclaim_resource_requests_storage_bytes{namespace="dbl-data"}), "pod", "$1", "persistentvolumeclaim", "(.*)")'
ratio_of() { "$GD_PY" "$DBL_ROOT/scripts/promq.py" "$RATIO_Q" --keys pod --max 6 2>/dev/null | awk -v p="\"$1\"" 'index($0,p){print $NF}' | tail -1; }
SIZE_SQL="select round((select sum(pg_database_size(datname)) from pg_database)/1048576)::int||'|'||(select round(coalesce(sum(size),0)/1048576)::int from pg_ls_waldir())"

echo "== facts: storage =="
sc="$(kd -n "$DBL_NAMESPACE" get pvc "$primary" -o jsonpath='{.spec.storageClassName}')"
exp="$(kd get sc "$sc" -o jsonpath='{.allowVolumeExpansion}')"
echo "storage class '$sc', allowVolumeExpansion='${exp:-<unset>}'"
kd -n "$DBL_NAMESPACE" get pvc -o custom-columns=NAME:.metadata.name,REQUEST:.spec.resources.requests.storage,CAPACITY:.status.capacity.storage | tee "$EV/pvc-before.txt"
echo "filesystem seen inside the primary pod for its data volume:"
kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- df -h /var/lib/postgresql/data 2>&1 | tail -2 | tee "$EV/df-in-pod.txt"
echo "host root filesystem: $(df -h / | tail -1)"

pout="n/a"; prc=99
if [ "$exp" = "true" ]; then
  echo "SKIPPING the resize attempt: the storage class allows expansion, so a patch would really resize the claim"
else
  pout="$(kd -n "$DBL_NAMESPACE" patch pvc "$primary" --type merge -p '{"spec":{"resources":{"requests":{"storage":"3Gi"}}}}' 2>&1)"; prc=$?
  echo "RESIZE ATTEMPT to 3Gi: rc=$prc: $(cut -c1-300 <<<"$pout")"
fi
req_after="$(kd -n "$DBL_NAMESPACE" get pvc "$primary" -o jsonpath='{.spec.resources.requests.storage}')"
echo "claim request after the attempt: $req_after"

free -m > "$EV/free-before.txt"; hf0="$fg"; hf_min="$fg"
mark="$(dbl_suspend_mark)"
GD_LEDGER=gd5
gd_fresh_ledger gd5 || exit 1
sleep 20
r0="$(ratio_of "$primary")"; echo "starting proxy ratio (Prometheus): ${r0:-?}"
echo "APPLYING DRILL THRESHOLD: disk ratio ${RATIO} (default 0.85)"
"$DBL_ROOT/scripts/apply-rules.sh" 93600 "$RATIO" || exit 1
RULES_CHANGED=1
sleep 45

dbl_pg_env rw
psql -qc 'drop table if exists dbl_junk' -c 'create table dbl_junk(id bigint, payload text)' || exit 1
JUNK=1
declare -A seen=(); order=""; rows=0; stop_reason=""; extra_until=""; filling=1; hold_until=""
echo "elapsed_s,junk_rows,db_mb,wal_mb,prom_ratio,alerts,host_free_gb" > "$EV/samples.csv"
t0="$(date +%s)"; fault_utc="$(dbl_now_utc)"; echo "FILL STARTED $fault_utc"
while true; do
  el=$(( $(date +%s) - t0 ))
  if [ "$filling" = 1 ] && [ -z "$extra_until" ]; then
    if ( dbl_pg_env rw; psql -qc "insert into dbl_junk select g, repeat(md5(random()::text),12) from generate_series(1,$BATCH_ROWS) g" ); then rows=$((rows + BATCH_ROWS)); fi
  fi
  smp="$(psql_p "$SIZE_SQL" 2>/dev/null)"; IFS='|' read -r dbm wmb <<<"$smp"
  pr="$(ratio_of "$primary")"
  al="$("${AMCTL[@]}" alerts 2>/dev/null | grep -o 'Dbl[A-Za-z]*' | sort -u | tr '\n' ' ')"
  hf="$(free_gb)"; if [ "$hf" -lt "$hf_min" ]; then hf_min="$hf"; fi
  echo "$el,$rows,${dbm:-?},${wmb:-?},${pr:-?},$al,$hf" >> "$EV/samples.csv"
  echo "  t=${el}s junk_rows=$rows db=${dbm:-?}MB wal=${wmb:-?}MB prom_ratio=${pr:-?} alerts: ${al:-none} | host free ${hf} GB"
  for n in $al; do if [ -z "${seen[$n]:-}" ]; then seen[$n]=$el; order="$order $n"; echo "ALERT $n visible after ${el} s"; fi; done
  if [ -n "${seen[DblPostgresDiskUsageHigh]:-}" ] && [ -z "$extra_until" ]; then extra_until=$(( el + 60 )); stop_reason="alert fired"; filling=0; fi
  if [ -n "$extra_until" ] && [ "$el" -ge "$extra_until" ]; then break; fi
  if [ "$filling" = 1 ] && [ -z "$extra_until" ]; then
    if awk -v r="${pr:-0}" -v c="$CAP" 'BEGIN{exit !(r+0 >= c+0)}'; then stop_reason="ratio cap ${CAP}"; filling=0; fi
    if [ "$filling" = 1 ] && [ "$hf" -lt "$FLOOR_GB" ]; then stop_reason="host disk floor ${FLOOR_GB} GB"; filling=0; fi
    if [ "$filling" = 1 ] && [ "$el" -ge "$MAX_SECS" ]; then stop_reason="time limit"; filling=0; fi
    if [ "$filling" = 0 ]; then hold_until=$(( el + HOLD_SECS )); echo "FILL PAUSED (${stop_reason}); no more junk, watching for up to ${HOLD_SECS} s"; fi
  elif [ -z "$extra_until" ] && [ -n "$hold_until" ] && [ "$el" -ge "$hold_until" ]; then
    stop_reason="${stop_reason}; the hold of ${HOLD_SECS} s ended without the alert"; break
  fi
  sleep 10
done
fire_el="${seen[DblPostgresDiskUsageHigh]:-}"
echo "fill stopped: $stop_reason; alerts in order of appearance:${order:- none}"
"${AMCTL[@]}" alerts | tee "$EV/alerts-at-peak.txt"
echo "--- sizes on every instance at the peak ---"
for p in $(kd -n "$DBL_NAMESPACE" get pods -o name | grep -E '/dblcluster-[0-9]+$' | cut -d/ -f2); do
  echo "  $p: $(kd -n "$DBL_NAMESPACE" exec "$p" -c postgres -- psql -U postgres -Atqc "$SIZE_SQL" 2>&1 | head -1) (db_MB|wal_MB)"
done | tee "$EV/sizes-at-peak.txt"

echo "CLEANUP $(dbl_now_utc): drop the junk table"
tc="$(date +%s)"
( dbl_pg_env rw; psql -qc 'drop table dbl_junk' ) && JUNK=""
psql_p 'checkpoint' >/dev/null; for _ in 1 2; do psql_p 'select pg_switch_wal()' >/dev/null; done
below=""
for _ in $(seq 1 60); do
  pr="$(ratio_of "$primary")"
  if [ -n "$pr" ] && awk -v r="$pr" -v t="$RATIO" 'BEGIN{exit !(r+0 < t+0)}'; then below=$(( $(date +%s) - tc )); break; fi
  sleep 5
done
echo "proxy ratio back under ${RATIO} after ${below:-never} s (now ${pr:-?})"
"${AMCTL[@]}" wait DblPostgresDiskUsageHigh gone 600; gg=$?
gone_s=$(( $(date +%s) - tc )); echo "alert gone: exit $gg, ${gone_s} s after the drop"
"$DBL_ROOT/scripts/apply-rules.sh" && RULES_CHANGED=""
thr="$(kd -n "$DBL_MON_NAMESPACE" get prometheusrule dbl-postgres-alerts -o jsonpath='{.metadata.annotations.dbl/thresholds}')"
echo "thresholds annotation now: $thr"
sleep 5
"$DBL_ROOT/scripts/ledger-stop.sh" gd5
dbl_pg_env rw
"$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd5/ack.log --err .dbl-state/ledger-gd5/err.log --report "$EV/ledger-compare.json"; lc=$?
dbl_suspend_check "$mark"; sg=$?
kd -n "$DBL_NAMESPACE" get pvc -o custom-columns=NAME:.metadata.name,REQUEST:.spec.resources.requests.storage,CAPACITY:.status.capacity.storage > "$EV/pvc-after.txt"
free -m > "$EV/free-after.txt"; echo "host free now: $(free_gb) GB (lowest during the drill: ${hf_min} GB, start: ${hf0} GB)"
"$DBL_ROOT/scripts/check-healthy.sh"

lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json")"; mg="$(jq -r '.max_gap_seconds' "$EV/ledger-compare.json")"
first="${order# }"; first="${first%% *}"; used=$(( hf0 - hf_min ))
echo "---- SCORECARD vs scenarios/GD5.md and scenarios/GD5-addendum2.md (written before the fault; run 2 uses what run 1 showed) ----"
echo "online volume expansion is not possible: storage class allowVolumeExpansion='${exp:-unset}', patch rc=$prc, claim still $req_after: $([ "$prc" -ne 0 ] && [ "$req_after" = "2Gi" ] && grep -qiE 'resiz|expan' <<<"$pout" && echo HIT || echo MISS)"
kv="$("$GD_PY" "$DBL_ROOT/scripts/promq.py" 'count(kubelet_volume_stats_used_bytes{namespace="dbl-data"}) or vector(0)' --max 1 2>/dev/null | awk '/ = /{print $NF}' | tail -1)"
echo "kubelet volume stats for the lab volumes, series count ${kv:-?} (0 means a proxy is needed): $([ "${kv:-x}" = "0" ] && echo HIT || echo MISS)"
echo "starting proxy ratio 0.30 to 0.38, got ${r0:-?}: $(gd_hit "${r0:-0}" 0.30 0.38)"
echo "DiskUsageHigh visible 180 to 330 s after the fill starts, got ${fire_el:-never}: $([ -n "$fire_el" ] && gd_hit "$fire_el" 180 330 || echo MISS)"
echo "it is the first alert to fire, first was '${first:-none}': $([ "$first" = "DblPostgresDiskUsageHigh" ] && echo HIT || echo MISS)"
echo "WAL archiving alert as a side effect (no prediction either way): $([ -n "${seen[DblPostgresWalArchivingFailing]:-}" ] && echo "YES, visible after ${seen[DblPostgresWalArchivingFailing]} s" || echo no)"
echo "ledger 0 lost and no gap above 3 s, got lost=$lost max_gap=${mg}: $([ "$lost" = 0 ] && awk -v g="$mg" 'BEGIN{exit !(g+0 <= 3)}' && echo HIT || echo MISS)"
echo "ratio under ${RATIO} within 180 s of the drop, got ${below:-never}: $([ -n "$below" ] && gd_hit "$below" 0 180 || echo MISS)"
echo "alert gone within 420 s of the drop, got ${gone_s}: $([ -n "$fire_el" ] && gd_hit "$gone_s" 0 420 || echo "not applicable, the alert never fired")"
echo "host disk use under 5 GB, got ${used} GB: $(gd_hit "$used" 0 5)"
echo "what Postgres does when a volume is really full: NOT TESTED (documented limit)"
valid=0; if [ "$sg" -eq 0 ] && [ -n "$fire_el" ] && [ "$gg" -eq 0 ] && [ "$lc" -le 1 ] && [ -n "$below" ] && [ "$thr" = "backup_age_s=93600,disk_ratio=0.85" ]; then valid=1; fi
jq -n --arg fault "$fault_utc" --arg exp "${exp:-unset}" --argjson prc "$prc" --arg pout "$(cut -c1-400 <<<"$pout")" --arg req "$req_after" --arg r0 "${r0:-}" \
  --arg fire "${fire_el:-}" --arg first "${first:-}" --arg order "$order" --arg stop "$stop_reason" --argjson rows "$rows" --arg below "${below:-}" --argjson gone "$gone_s" \
  --argjson used "$used" --argjson hf0 "$hf0" --argjson hfmin "$hf_min" --argjson ratio "$RATIO" --argjson valid "$valid" --arg thr "$thr" \
  --argjson c "$(jq -c '{acked_count, lost_acked_count, gap_count, max_gap_seconds}' "$EV/ledger-compare.json")" \
  '{gd:"GD5", valid:($valid==1), fill_started_utc:$fault, drill_threshold_ratio:$ratio, storage_class_allow_expansion:$exp, resize_rc:$prc, resize_message:$pout, claim_after:$req,
    starting_ratio:$r0, disk_alert_visible_after_seconds:$fire, first_alert:$first, alerts_in_order:$order, stop_reason:$stop, junk_rows:$rows, ratio_back_under_threshold_seconds:$below,
    alert_gone_seconds_after_drop:$gone, host_free_gb_start:$hf0, host_free_gb_lowest:$hfmin, host_disk_used_gb:$used, thresholds_after:$thr, ledger:$c}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD5 RESULT: VALID RUN"; exit 0; fi
echo "GD5 RESULT: INVALID (suspend_guard=$sg alert=${fire_el:-none} gone=$gg ledger_exit=$lc below=${below:-none} thresholds='$thr')"; exit 1
