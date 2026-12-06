#!/usr/bin/env bash
# GD8 part 2: the namespace is already gone (part 1 delivered the fault). Runs the rebuild and measures it from the start of the rebuild.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
EV="$DBL_ROOT/evidence/gd8"; MIN_FREE_GB="${DBL_MIN_FREE_GB:-10}"; GD_LEDGER=gd8
trap gd_cleanup EXIT
dbl_require_context
free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }
fg="$(free_gb)"
if [ "$fg" -lt "$MIN_FREE_GB" ]; then echo "REFUSING: only ${fg} GB free on the host disk, need ${MIN_FREE_GB} GB (the rebuild restores into new volumes)" >&2; exit 1; fi
if kd get ns dbl-data >/dev/null 2>&1; then echo "REFUSING: the namespace dbl-data exists; part 2 only runs after the namespace is gone" >&2; exit 1; fi
"$DBL_ROOT/scripts/require-prediction.sh" GD8-recovery || exit 1
inh="$(systemd-inhibit --list --no-pager 2>/dev/null)"
if ! grep -q 'dbl-lab' <<<"$inh"; then echo "REFUSING: no sleep inhibitor named dbl-lab" >&2; exit 1; fi
ready="$(kd -n dbl-objstore get deploy dbl-objstore -o jsonpath='{.status.readyReplicas}')"
if [ "$ready" != "1" ]; then echo "REFUSING: the object store is not running" >&2; exit 1; fi
if [ ! -f "$EV/gd8-run.txt" ]; then echo "REFUSING: part 1 left no evidence/gd8/gd8-run.txt" >&2; exit 1; fi
fault_utc="$(awk '/^FAULT /{sub(/:$/,"",$2); print $2; exit}' "$EV/gd8-run.txt")"
mk_iso="$(sed -n 's/^archived; switch marker //p' "$EV/gd8-run.txt" | head -1)"
roles0="$(sed -n 's/^role settings before: //p' "$EV/gd8-run.txt" | head -1)"
if [ -z "$fault_utc" ] || [ -z "$mk_iso" ] || [ -z "$roles0" ]; then echo "REFUSING: could not read the fault time, marker or role settings from part 1" >&2; exit 1; fi
fault_epoch="$(date -u -d "$fault_utc" +%s.%N)"
ACK="$DBL_ROOT/.dbl-state/ledger-gd8/ack.log"
if [ ! -s "$ACK" ]; then echo "REFUSING: the part 1 ledger file is missing" >&2; exit 1; fi
cnt() { "$DBL_ROOT/scripts/objstore-ls.sh" "$1" 2>/dev/null | grep -c "$2"; }
old_base0="$(cnt dblcluster/ 'base/')"; old_wal0="$(cnt dblcluster/ 'wals/')"
echo "part 1 facts: fault $fault_utc, switch marker $mk_iso, role settings before '$roles0'; old archive $old_base0 base / $old_wal0 WAL objects; ledger acks so far $(wc -l < "$ACK")"
free -m > "$EV/free-before-part2.txt"
mark="$(dbl_suspend_mark)"
roleq() { psql -Atqc "select coalesce(array_to_string(rolconfig, ','), 'none') from pg_roles where rolname='dbl_app'"; }
ackn() { wc -l < "$ACK"; }
base="$(ackn)"
"$DBL_ROOT/scripts/ledger-start.sh" gd8 || exit 1
t0="$(date +%s.%N)"; echo "REBUILD STARTED $(dbl_now_utc)"
"$DBL_ROOT/scripts/rebuild-from-backup.sh" dblcluster dblcluster2 2>&1 | tee "$EV/rebuild.txt"; rrc=${PIPESTATUS[0]}
rb_s="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"
echo "rebuild script exit $rrc after ${rb_s} s"
if [ "$rrc" -ne 0 ]; then echo "GD8 PART 2 RESULT: INVALID (the rebuild script failed; the cluster does not exist)"; exit 1; fi
accepted=""
while [ "$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{print int(n-t)}')" -lt 1500 ]; do
  cur="$(ackn)"
  if [ "$cur" -gt "$base" ]; then accepted="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"; break; fi
  sleep 2
done
echo "FIRST ACKNOWLEDGED WRITE ${accepted:-NEVER} s after the start of the rebuild"
healthy=""; streak=0
for _ in $(seq 1 180); do
  if "$DBL_ROOT/scripts/check-healthy.sh" >/dev/null 2>&1; then streak=$((streak + 1)); else streak=0; fi
  if [ "$streak" -ge 3 ]; then healthy="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"; break; fi
  sleep 5
done
echo "cluster healthy with 3 of 3 instances and 2 streaming: ${healthy:-NEVER} s after the start of the rebuild"
kd apply -f k8s/scheduledbackup.yaml >/dev/null
bk=0
for _ in $(seq 1 75); do
  bk="$(kd -n dbl-data get backup -o json | jq -r '[.items[] | select(.status.phase=="completed")] | length')"
  if [ "${bk:-0}" -ge 1 ]; then break; fi
  sleep 8
done
bk_s="$(awk -v n="$(date +%s.%N)" -v t="$t0" 'BEGIN{printf "%.1f", n-t}')"
echo "first base backup of the new archive: completed=${bk} at ${bk_s} s"
sleep 5
"$DBL_ROOT/scripts/ledger-stop.sh" gd8
dbl_pg_env rw
lc=2
for _ in 1 2 3 4; do
  "$GD_PY" ledger/compare.py --ack "$ACK" --err "$DBL_ROOT/.dbl-state/ledger-gd8/err.log" --report "$EV/ledger-compare.json"; lc=$?
  if [ "$lc" -ne 2 ]; then break; fi
  sleep 4
done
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
contiguous = bool(ls) and ls == list(range(ls[0], ls[0] + len(ls)))
tail = contiguous and all(s in set(ls) for s, _ in acks if s >= ls[0])
later = bool(ls) and all(t > mk for _, t in lost)
print(f"LOST={len(lost)} TAIL={tail if ls else 'n/a'} ALL_AFTER_SWITCH={later if ls else 'n/a'} FIRST_LOST={ls[0] if ls else 'n/a'} ACKED={len(acks)}")
PYEOF
)"
echo "lost-row check: $tail_out"
t_last="$(sed -n "${base}p" "$ACK" | cut -d, -f2)"; t_first="$(sed -n "$((base + 1))p" "$ACK" | cut -d, -f2)"
outage="n/a"
if [ -n "$t_first" ]; then outage="$(awk -v a="$(date -u -d "$t_first" +%s.%N)" -v b="$(date -u -d "$t_last" +%s.%N)" 'BEGIN{printf "%.0f", a-b}')"; fi
since_delete="$(awk -v t="$t0" -v f="$fault_epoch" -v a="${accepted:-0}" 'BEGIN{printf "%.0f", (t-f)+a}')"
echo "write outage between the last acknowledgement of part 1 ($t_last) and the first of part 2 ($t_first): ${outage} s; from the delete command to the first new acknowledgement: ${since_delete} s (includes my waiting and investigating, NOT an RTO)"
dbl_suspend_check "$mark"; sg=$?
roles1="$(roleq)"; echo "role settings after: $roles1"
ns_created="$(kd get ns dbl-data -o jsonpath='{.metadata.creationTimestamp}')"
new_base="$(cnt dblcluster2/ 'base/')"; new_wal="$(cnt dblcluster2/ 'wals/')"; old_base1="$(cnt dblcluster/ 'base/')"; old_wal1="$(cnt dblcluster/ 'wals/')"
echo "archive dblcluster (old): base ${old_base0}->${old_base1}, wal ${old_wal0}->${old_wal1}; archive dblcluster2 (new): base ${new_base}, wal ${new_wal}"
kd -n dbl-data get pods --no-headers | awk '{print "  ", $1, $2, $3}'
kubectl cnpg status dblcluster -n dbl-data --context "$DBL_CONTEXT" > "$EV/cnpg-status-after.txt" 2>&1
inv_line="$("$DBL_ROOT/scripts/limits-inventory.sh" | tail -1)"; echo "$inv_line"
free -m > "$EV/free-after-part2.txt"
alerts_now="$("${AMCTL[@]}" alerts | grep -o 'Dbl[A-Za-z]*' | sort -u | tr '\n' ' ')"; echo "alerts active right now: ${alerts_now:-none}"
"$DBL_ROOT/scripts/check-healthy.sh"

lost="$(jq -r '.lost_acked_count' "$EV/ledger-compare.json" 2>/dev/null)"; lost="${lost:-n/a}"
echo "---- SCORECARD vs scenarios/GD8-recovery.md (written before part 2); the pre-registered total from the delete command is NOT MEASURED ----"
v=MISS; if [ "$rrc" -eq 0 ]; then v=HIT; fi
echo "the rebuild script exits 0 with no manual step: ${v}"
v=MISS; if [ -n "$accepted" ]; then v="$(gd_hit "$accepted" 300 540)"; fi
echo "first acknowledged write 300 to 540 s after the start of the rebuild, got ${accepted:-never}: ${v}"
v=MISS; if [ -n "$healthy" ]; then v="$(gd_hit "$healthy" 420 780)"; fi
echo "healthy 3 of 3 in 420 to 780 s, got ${healthy:-never}: ${v}"
v=MISS; if [ "${bk:-0}" -ge 1 ]; then v="$(gd_hit "$(awk -v b="$bk_s" -v h="${healthy:-0}" 'BEGIN{print b-h}')" 0 300)"; fi
echo "first base backup within 300 s after healthy, got $(awk -v b="$bk_s" -v h="${healthy:-0}" 'BEGIN{printf "%.0f", b-h}') s: ${v}"
v=MISS; if [ "$lost" != "n/a" ]; then v="$(gd_hit "$lost" 0 50)"; fi
echo "lost acknowledged writes 0 to 50, got ${lost}: ${v}"
v=MISS
if grep -q 'TAIL=True ALL_AFTER_SWITCH=True' <<<"$tail_out"; then v=HIT; elif [ "$lost" = "0" ]; then v="HIT (nothing lost)"; fi
echo "every lost row is a contiguous tail later than the forced switch: ${tail_out}: ${v}"
v=MISS; if [ "$roles1" = "$roles0" ]; then v=HIT; fi
echo "role settings came back: before '${roles0}', after '${roles1}': ${v}"
v=MISS; if [ "$old_base0" = "$old_base1" ] && [ "$old_wal0" = "$old_wal1" ]; then v=HIT; fi
echo "the old archive is untouched (base ${old_base0}->${old_base1}, wal ${old_wal0}->${old_wal1}): ${v}"
v=MISS; if [[ "$inv_line" == INVENTORY\ PASS* ]]; then v=HIT; fi
echo "every container has a memory limit after the rebuild: ${v}"
v=MISS; if [[ "$ns_created" > "${fault_utc:0:19}" ]]; then v=HIT; fi
echo "the new namespace was created after the fault (${ns_created}): ${v}"
v=no; if grep -q DblPostgresInstanceDown <<<"$alerts_now"; then v=still; fi
echo "InstanceDown after the rebuild: ${v} (it should have resolved once the PodMonitor and cluster were back)"
echo "pre-registered total from the delete command (360 to 720 s, target 900 s): NOT MEASURED; ${since_delete} s elapsed up to the first new write, of which most was waiting"
valid=0; if [ "$sg" -eq 0 ] && [ "$rrc" -eq 0 ] && [ -n "$accepted" ] && [ -n "$healthy" ] && [ "${bk:-0}" -ge 1 ] && [ "$lc" -le 1 ]; then valid=1; fi
jq -n --arg fault "$fault_utc" --arg mk "$mk_iso" --arg rb "$rb_s" --arg acc "${accepted:-}" --arg hl "${healthy:-}" --arg bks "$bk_s" --arg lost "$lost" --arg tailo "$tail_out" \
  --arg r0 "$roles0" --arg r1 "$roles1" --arg al "$alerts_now" --arg outage "$outage" --arg since "$since_delete" --argjson valid "$valid" \
  --argjson ob "$old_base0" --argjson ob2 "$old_base1" --argjson ow "$old_wal0" --argjson ow2 "$old_wal1" --argjson nb "$new_base" --argjson nw "$new_wal" \
  '{gd:"GD8 part 2", valid:($valid==1), fault_utc:$fault, forced_wal_switch_marker_utc:$mk, clock_starts:"start of the rebuild script", rebuild_script_seconds:$rb, first_ack_seconds:$acc,
    healthy_3_of_3_seconds:$hl, first_new_backup_seconds:$bks, lost_acknowledged:$lost, lost_row_check:$tailo, write_outage_between_acks_seconds:$outage,
    seconds_from_delete_command_to_first_new_ack_NOT_AN_RTO:$since, role_settings_before:$r0, role_settings_after:$r1, alerts_now:$al,
    old_archive_base:[$ob,$ob2], old_archive_wal:[$ow,$ow2], new_archive_base:$nb, new_archive_wal:$nw}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD8 PART 2 RESULT: VALID RUN"; exit 0; fi
echo "GD8 PART 2 RESULT: INVALID (suspend_guard=$sg rebuild=$rrc accepted=${accepted:-no} healthy=${healthy:-no} backup=${bk:-0} ledger_exit=$lc)"; exit 1
