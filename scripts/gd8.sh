#!/usr/bin/env bash
# GD8: total loss. Deletes the namespace dbl-data (cluster, volumes, app secret, pooler, PodMonitor, NodePort services). Only the object store survives.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
EV="$DBL_ROOT/evidence/gd8"; MIN_FREE_GB="${DBL_MIN_FREE_GB:-10}"; SAMP=""
# shellcheck disable=SC2329  # invoked indirectly, via trap
gd8_cleanup() { if [ -n "$SAMP" ]; then kill "$SAMP" 2>/dev/null; fi; gd_cleanup; }
trap gd8_cleanup EXIT
dbl_require_context
if [ "$DBL_NAMESPACE" != "dbl-data" ]; then echo "REFUSING: the namespace to delete is '$DBL_NAMESPACE', expected dbl-data" >&2; exit 1; fi
if [ "${DBL_GD8_CONFIRM:-}" != "delete-dbl-data" ]; then echo "REFUSING: this drill DELETES the namespace dbl-data; set DBL_GD8_CONFIRM=delete-dbl-data to confirm" >&2; exit 1; fi
free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }
fg="$(free_gb)"
if [ "$fg" -lt "$MIN_FREE_GB" ]; then echo "REFUSING: only ${fg} GB free on the host disk, need ${MIN_FREE_GB} GB (the rebuild restores into new volumes)" >&2; exit 1; fi
dbl_drill_preflight GD8 || exit 1
"$DBL_ROOT/scripts/require-prediction.sh" GD8-addendum || exit 1
cnt() { "$DBL_ROOT/scripts/objstore-ls.sh" "$1" 2>/dev/null | grep -c "$2"; }
nb="$(kd -n "$DBL_NAMESPACE" get backup -o json | jq '[.items[] | select(.status.phase=="completed")] | length')"
if [ "$nb" -lt 1 ]; then echo "REFUSING: no completed backup" >&2; exit 1; fi
kd -n dbl-objstore get deploy dbl-objstore -o jsonpath='{.status.readyReplicas}' | grep -qx 1 || { echo "REFUSING: the object store is not running" >&2; exit 1; }
old_base="$(cnt dblcluster/ 'base/')"; old_wal="$(cnt dblcluster/ 'wals/')"
if [ "$old_base" -lt 1 ] || [ "$old_wal" -lt 1 ]; then echo "REFUSING: the bucket has ${old_base} base objects and ${old_wal} WAL objects under dblcluster/" >&2; exit 1; fi
echo "preflight ok: $nb completed backups, bucket dblcluster/: $old_base base objects, $old_wal WAL objects"
mkdir -p "$EV"
free -m > "$EV/free-before.txt"; head -3 "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
ns_uid0="$(kd get ns dbl-data -o jsonpath='{.metadata.uid}')"
cl_uid0="$(kd -n dbl-data get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.metadata.uid}')"
primary="$(kd -n dbl-data get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
psql_p() { kd -n dbl-data exec "$primary" -c postgres -- psql -U postgres -Atqc "$1"; }
roleq() { psql -Atqc "select coalesce(array_to_string(rolconfig, ','), 'none') from pg_roles where rolname='dbl_app'"; }
dbl_pg_env rw; roles0="$(roleq)"; echo "role settings before: $roles0"
GD_LEDGER=gd8
gd_fresh_ledger gd8 || exit 1
rm -f "$EV/primary-poll.txt" "$EV/alerts-during.txt"
gd_poller_start "$EV/primary-poll.txt"
( while true; do echo "$(date -u +%H:%M:%S)Z $("${AMCTL[@]}" alerts 2>/dev/null | grep -o 'Dbl[A-Za-z]*' | sort -u | tr '\n' ' ')" >> "$EV/alerts-during.txt"; sleep 5; done ) &
SAMP=$!
sleep 30
echo "forcing a WAL switch and waiting until it is archived (only to make the run measurable)"
mk_epoch="$(psql_p 'select extract(epoch from clock_timestamp())')"
mk_iso="$(date -u -d "@$mk_epoch" +%Y-%m-%dT%H:%M:%S.%6NZ)"
psql_p 'select pg_switch_wal()' >/dev/null; psql_p 'select pg_switch_wal()' >/dev/null
arch=""
for _ in $(seq 1 40); do
  r="$(psql_p "select coalesce(last_archived_time > to_timestamp($mk_epoch), false) from pg_stat_archiver" 2>/dev/null | tr -d '[:space:]')"
  if [ "$r" = "t" ]; then arch=1; break; fi
  sleep 2
done
if [ -z "$arch" ]; then echo "REFUSING: the WAL switch was not archived, nothing was deleted"; exit 1; fi
echo "archived; switch marker $mk_iso"
t0="$(date +%s.%N)"; fault_utc="$(date -u +%Y-%m-%dT%H:%M:%S.%6NZ)"
echo "FAULT $fault_utc: kubectl delete namespace dbl-data"
kd delete namespace dbl-data --wait=false >/dev/null
kd wait --for=delete namespace/dbl-data --timeout=900s >/dev/null 2>&1
ns_gone_s="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"
if kd get ns dbl-data >/dev/null 2>&1; then echo "FAIL: the namespace still exists after ${ns_gone_s} s"; exit 1; fi
echo "namespace gone after ${ns_gone_s} s (cluster, volumes and secrets deleted with it)"
echo "REBUILD $(dbl_now_utc)"
"$DBL_ROOT/scripts/rebuild-from-backup.sh" dblcluster dblcluster2 2>&1 | tee "$EV/rebuild.txt"; rrc=${PIPESTATUS[0]}
rb_s="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"
echo "rebuild script exit $rrc, ${rb_s} s after the fault"
if [ "$rrc" -ne 0 ]; then echo "GD8 RESULT: INVALID (rebuild failed; the cluster does not exist; run: ./scripts/rebuild-from-backup.sh dblcluster dblcluster2)"; exit 1; fi

ackn() { wc -l < "$DBL_ROOT/.dbl-state/ledger-gd8/ack.log"; }
prev="$(ackn)"; last_change="$(date +%s)"; outage=""; accepted=""
while [ "$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{print int(n-t)}')" -lt 1500 ]; do
  cur="$(ackn)"
  if [ "$cur" -gt "$prev" ]; then
    if [ -n "$outage" ]; then accepted="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"; break; fi
    prev="$cur"; last_change="$(date +%s)"
  elif [ -z "$outage" ] && [ $(( $(date +%s) - last_change )) -ge 6 ]; then outage=1; echo "write outage seen"; fi
  sleep 2
done
echo "WRITES ACCEPTED AGAIN ${accepted:-NEVER} s after the fault (the ledger's own first acknowledgement after the outage)"
healthy=""; streak=0
for _ in $(seq 1 180); do
  if "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then streak=$((streak + 1)); else streak=0; fi
  if [ "$streak" -ge 3 ]; then healthy="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"; break; fi
  sleep 5
done
echo "cluster healthy with 3 of 3 instances, 2 streaming: ${healthy:-NEVER} s after the fault"
kd apply -f k8s/scheduledbackup.yaml >/dev/null
bk=""; for _ in $(seq 1 75); do bk="$(kd -n dbl-data get backup -o json | jq -r '[.items[] | select(.status.phase=="completed")] | length')"; if [ "${bk:-0}" -ge 1 ]; then break; fi; sleep 8; done
bk_s="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"
echo "first base backup of the new archive: completed=${bk:-0} at ${bk_s} s after the fault"
sleep 5
gd_poller_stop; kill "$SAMP" 2>/dev/null; SAMP=""
"$DBL_ROOT/scripts/ledger-stop.sh" gd8
dbl_pg_env rw
lc=2; for _ in 1 2 3 4; do "$GD_PY" ledger/compare.py --ack .dbl-state/ledger-gd8/ack.log --err .dbl-state/ledger-gd8/err.log --report "$EV/ledger-compare.json"; lc=$?; if [ "$lc" -ne 2 ]; then break; fi; sleep 4; done
tail_out="$("$GD_PY" - "$mk_iso" <<'PYEOF'
import datetime as dt
import sys
import psycopg
mk = dt.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
acks = []
for line in open(".dbl-state/ledger-gd8/ack.log"):
    line = line.strip()
    if line:
        s, t = line.split(",", 1)
        acks.append((int(s), dt.datetime.fromisoformat(t.replace("Z", "+00:00"))))
with psycopg.connect(connect_timeout=5) as c:
    tab = {r[0] for r in c.execute("SELECT seq FROM ledger")}
lost = [(s, t) for s, t in acks if s not in tab]
ls = sorted(s for s, _ in lost)
tail = bool(ls) and ls == list(range(ls[0], ls[0] + len(ls))) and all(s in set(ls) for s, _ in acks if s >= ls[0])
later = bool(ls) and all(t > mk for _, t in lost)
print(f"LOST={len(lost)} TAIL={tail if ls else 'n/a'} ALL_AFTER_SWITCH={later if ls else 'n/a'} FIRST_LOST={ls[0] if ls else 'n/a'}")
PYEOF
)"
echo "lost-row check: $tail_out"
"$GD_PY" scripts/gd_analyze.py .dbl-state/ledger-gd8/ack.log .dbl-state/ledger-gd8/err.log "$fault_utc" "$EV/primary-poll.txt" "$primary" "$EV/analysis.json" >/dev/null; ac=$?
dbl_suspend_check "$mark"; sg=$?
roles1="$(roleq)"; echo "role settings after: $roles1"
ns_uid1="$(kd get ns dbl-data -o jsonpath='{.metadata.uid}')"; cl_uid1="$(kd -n dbl-data get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.metadata.uid}')"
new_base="$(cnt dblcluster2/ 'base/')"; new_wal="$(cnt dblcluster2/ 'wals/')"; old_base2="$(cnt dblcluster/ 'base/')"; old_wal2="$(cnt dblcluster/ 'wals/')"
echo "archive dblcluster (old, evidence): base ${old_base}->${old_base2}, wal ${old_wal}->${old_wal2}; archive dblcluster2 (new): base ${new_base}, wal ${new_wal}"
kd -n dbl-data get pods --no-headers | awk '{print "  ", $1, $2, $3}'
kubectl cnpg status dblcluster -n dbl-data --context "$DBL_CONTEXT" > "$EV/cnpg-status-after.txt" 2>&1
"$DBL_ROOT/scripts/limits-inventory.sh" | tail -1 | tee "$EV/inventory-after.txt"; inv=${PIPESTATUS[0]}
free -m > "$EV/free-after.txt"
alerts_seen="$(grep -o 'Dbl[A-Za-z]*' "$EV/alerts-during.txt" | sort -u | tr '\n' ' ')"; echo "alerts seen during the drill: ${alerts_seen:-none}"
"$DBL_ROOT/scripts/check-healthy.sh"

lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json" 2>/dev/null || echo n/a)"
tot="$(awk -v a="${accepted:-0}" 'BEGIN{print a+0}')"
echo "---- SCORECARD vs scenarios/GD8.md and scenarios/GD8-addendum.md (written before the fault) ----"
echo "the namespace and the cluster are new objects (uids changed): $([ "$ns_uid0" != "$ns_uid1" ] && [ "$cl_uid0" != "$cl_uid1" ] && echo HIT || echo MISS)"
echo "nothing that lived only in the deleted namespace was needed (rebuild script exit ${rrc}, no manual step): $([ "$rrc" -eq 0 ] && echo HIT || echo MISS)"
echo "time from 'it is gone' to 'writes accepted again' 360 to 720 s predicted, got ${accepted:-never} s: $([ -n "$accepted" ] && gd_hit "$tot" 360 720 || echo MISS); target 900 s or less: $([ -n "$accepted" ] && gd_hit "$tot" 0 900 || echo MISS)"
echo "lost acknowledged writes between 0 and 300 predicted, got ${lost}: $([ "$lost" != n/a ] && gd_hit "$lost" 0 300 || echo MISS)"
echo "lost acknowledged writes expected 0 after the forced switch, got ${lost}: $([ "$lost" = 0 ] && echo HIT || echo MISS)"
tail_v=MISS
if grep -q 'TAIL=True ALL_AFTER_SWITCH=True' <<<"$tail_out"; then tail_v=HIT; elif [ "$lost" = 0 ]; then tail_v="HIT (nothing lost)"; fi
echo "every lost row is a contiguous tail later than the forced switch (recoverable to the last archived WAL): ${tail_out}: ${tail_v}"
echo "role settings (lock_timeout 3s, idle timeout 10s) came back: before '${roles0}', after '${roles1}': $([ "$roles1" = "$roles0" ] && echo HIT || echo MISS)"
echo "alert rules and dashboard survived (other namespaces) and InstanceDown fired during the rebuild: $(grep -q DblPostgresInstanceDown <<<"$alerts_seen" && echo "YES" || echo "no")"
echo "the old archive stayed untouched (base ${old_base}->${old_base2}, wal ${old_wal}->${old_wal2}): $([ "$old_base" = "$old_base2" ] && [ "$old_wal" = "$old_wal2" ] && echo HIT || echo MISS)"
echo "a first base backup exists under the NEW server name (base objects ${new_base}): $([ "${new_base:-0}" -ge 1 ] && echo HIT || echo MISS)"
echo "every container has a memory limit again after the rebuild (the LimitRange came back first): $([ "$inv" -eq 0 ] && echo HIT || echo MISS)"
valid=0; if [ "$sg" -eq 0 ] && [ "$rrc" -eq 0 ] && [ -n "$accepted" ] && [ -n "$healthy" ] && [ "${bk:-0}" -ge 1 ] && [ "$lc" -le 1 ] && [ "$ac" -eq 0 ]; then valid=1; fi
jq -n --arg fault "$fault_utc" --arg mk "$mk_iso" --arg ns "$ns_gone_s" --arg rb "$rb_s" --arg acc "${accepted:-}" --arg hl "${healthy:-}" --arg bk "$bk_s" \
  --arg lost "$lost" --arg tailo "$tail_out" --arg r0 "$roles0" --arg r1 "$roles1" --arg al "$alerts_seen" --argjson valid "$valid" \
  --argjson ob "$old_base" --argjson ob2 "$old_base2" --argjson ow "$old_wal" --argjson ow2 "$old_wal2" --argjson nb "$new_base" --argjson nw "$new_wal" \
  '{gd:"GD8", valid:($valid==1), fault_utc:$fault, forced_wal_switch_marker_utc:$mk, namespace_gone_seconds:$ns, rebuild_applied_seconds:$rb, writes_accepted_seconds:$acc,
    healthy_3_of_3_seconds:$hl, first_new_backup_seconds:$bk, lost_acknowledged:$lost, lost_row_check:$tailo, role_settings_before:$r0, role_settings_after:$r1, alerts_seen:$al,
    old_archive_base:[$ob,$ob2], old_archive_wal:[$ow,$ow2], new_archive_base:$nb, new_archive_wal:$nw}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD8 RESULT: VALID RUN"; exit 0; fi
echo "GD8 RESULT: INVALID (suspend_guard=$sg rebuild=$rrc accepted=${accepted:-no} healthy=${healthy:-no} backup=${bk:-0} ledger_exit=$lc analysis=$ac)"; exit 1
