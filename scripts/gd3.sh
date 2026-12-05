#!/usr/bin/env bash
# GD3: the fat-finger DROP TABLE. Note the UTC time, drop the table, recover into a NEW cluster one second before, verify against the ledger.
# Usage: gd3.sh [recovery-cluster-name]
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=drill-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/drill-lib.sh"
# shellcheck source=gd-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/gd-lib.sh"
cd "$DBL_ROOT" || exit 1
NAME="${1:-dblgd3}"
EV="$DBL_ROOT/evidence/gd3"
LPORT=25095
PF=""
# shellcheck disable=SC2329  # invoked indirectly, via trap
gd3_cleanup() {
  if [ -n "$PF" ]; then pkill -P "$PF" 2>/dev/null; kill "$PF" 2>/dev/null; fi
  gd_cleanup
}
trap gd3_cleanup EXIT
case "$NAME" in dbl*) ;; *) echo "REFUSING: recovery cluster name must start with dbl" >&2; exit 1 ;; esac
if [ "$NAME" = "$DBL_PG_CLUSTER" ]; then echo "REFUSING: never recover over the live cluster $DBL_PG_CLUSTER (damaged data stays as evidence)" >&2; exit 1; fi
dbl_require_context
if kd -n "$DBL_NAMESPACE" get cluster "$NAME" >/dev/null 2>&1; then echo "REFUSING: cluster $NAME already exists" >&2; exit 1; fi
if ss -ltn | grep -qE ":${LPORT}\b"; then echo "REFUSING: port $LPORT already in use" >&2; exit 1; fi
dbl_drill_preflight GD3 || exit 1
nb="$(kd -n "$DBL_NAMESPACE" get backup -o json | jq '[.items[] | select(.status.phase=="completed")] | length')"
if [ "$nb" -lt 1 ]; then echo "REFUSING: no completed base backup to recover from" >&2; exit 1; fi
echo "completed base backups: $nb"
mkdir -p "$EV"
free -m > "$EV/free-before.txt"; head -3 "$EV/free-before.txt"
mark="$(dbl_suspend_mark)"
pods_sig() { kd -n "$DBL_NAMESPACE" get pods -o json | jq -r '[.items[] | select(.metadata.name|test("^dblcluster-[0-9]+$")) | .metadata.name+"="+.metadata.creationTimestamp] | sort | join(" ")'; }
pods_before="$(pods_sig)"

dbl_pg_env rw
psql -qc 'DROP TABLE IF EXISTS orders' -c 'CREATE TABLE orders (seq bigint PRIMARY KEY, customer int NOT NULL, amount_cents int NOT NULL, ts timestamptz NOT NULL DEFAULT clock_timestamp())' || exit 1
GD_LEDGER=gd3
rm -rf "$DBL_ROOT/.dbl-state/ledger-gd3" "$DBL_ROOT/.dbl-state/ledger-gd3.pid" "$DBL_ROOT/.dbl-state/ledger-gd3.stdout"
"$GD_PY" ledger/ledger.py --init >/dev/null || exit 1
psql -qc 'TRUNCATE ledger' || exit 1
DBL_ORDERS=1 "$DBL_ROOT/scripts/ledger-start.sh" gd3 || exit 1
sleep 20
rows_before="$(psql -Atqc 'select count(*) from orders')"
echo "orders rows before the drop: $rows_before"

drop_out="$(psql -Atq -v ON_ERROR_STOP=1 <<'SQL'
select to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"') as t0 \gset
drop table orders;
select to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"') as t1 \gset
\echo DROP_T0=:t0
\echo DROP_T1=:t1
SQL
)"
drop_epoch="$(date +%s.%N)"
T0="$(grep '^DROP_T0=' <<<"$drop_out" | cut -d= -f2)"; T1="$(grep '^DROP_T1=' <<<"$drop_out" | cut -d= -f2)"
if [ -z "$T0" ] || [ -z "$T1" ]; then echo "FAIL: could not read the drop time"; exit 1; fi
TARGET="$(python3 - "$T0" <<'PYEOF'
import datetime as dt
import sys
t = dt.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")) - dt.timedelta(seconds=1)
print(t.strftime("%Y-%m-%dT%H:%M:%S.%f") + "Z")
PYEOF
)"
echo "FAULT (UTC, database clock): DROP TABLE orders ran between $T0 and $T1"
echo "recovery target (drop minus 1 s): $TARGET"

dbl_pg_env ro
rep_s=""
for _ in $(seq 1 80); do
  if [ "$(psql -Atqc "select to_regclass('public.orders') is null" 2>/dev/null)" = "t" ]; then
    rep_s="$(awk -v n="$(date +%s.%N)" -v d="$drop_epoch" 'BEGIN{printf "%.1f", n-d}')"; break
  fi
  sleep 0.5
done
echo "the replicas show the table as gone ${rep_s:-NEVER} s after the drop (replication copied the mistake)"
sleep 5
"$DBL_ROOT/scripts/ledger-stop.sh" gd3
dbl_pg_env rw
gone="$(psql -Atqc "select to_regclass('public.orders') is null")"
echo "orders missing on the primary: $gone"
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
for _ in 1 2; do kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc 'select pg_switch_wal()' >/dev/null; done
arch=""
for _ in $(seq 1 40); do
  r="$(kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc "select coalesce(last_archived_time > '$T1'::timestamptz, false) from pg_stat_archiver" 2>/dev/null | tr -d '[:space:]')"
  if [ "$r" = "t" ]; then arch=1; break; fi
  sleep 3
done
echo "WAL containing the drop is archived: ${arch:-NO}"
if [ -z "$arch" ] || [ "$gone" != "t" ]; then echo "GD3 RESULT: INVALID (archive=${arch:-no} gone=$gone)"; exit 1; fi

YAML="$EV/restore-$NAME.yaml"
cat > "$YAML" <<YEOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $NAME
  namespace: $DBL_NAMESPACE
spec:
  description: "GD3 point-in-time recovery of $DBL_PG_CLUSTER, archiving deliberately OFF"
  instances: 1
  enableSuperuserAccess: false
  bootstrap:
    recovery:
      source: dbl-origin
      database: dblapp
      owner: dbl_app
      secret:
        name: dbl-app-creds
      recoveryTarget:
        targetTime: "$TARGET"
  externalClusters:
    - name: dbl-origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: dbl-store
          serverName: $DBL_PG_CLUSTER
  storage:
    size: 2Gi
    storageClass: standard
  resources:
    requests: {cpu: 250m, memory: 512Mi}
    limits: {cpu: "1", memory: 512Mi}
  affinity:
    enablePodAntiAffinity: true
    podAntiAffinityType: preferred
    tolerations:
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
YEOF
t_r0="$(date +%s)"; echo "RECOVERY STARTED $(dbl_now_utc)"
kd apply -f "$YAML" || { echo "FAIL: apply rejected"; exit 1; }
ready=""; i=0
while [ "$i" -lt 90 ]; do
  r="$(kd -n "$DBL_NAMESPACE" get cluster "$NAME" -o jsonpath='{.status.readyInstances}' 2>/dev/null || true)"
  ph="$(kd -n "$DBL_NAMESPACE" get cluster "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [ $((i % 3)) -eq 0 ]; then echo "$(date -u +%H:%M:%SZ) phase='${ph}' ready='${r}'"; fi
  if [ "$r" = "1" ] && [ "$ph" = "Cluster in healthy state" ]; then ready=1; break; fi
  i=$((i + 1)); sleep 10
done
restore_s=$(( $(date +%s) - t_r0 ))
if [ -z "$ready" ]; then echo "FAIL: recovery not healthy after $restore_s s; left in place for inspection"; kd -n "$DBL_NAMESPACE" get pods | grep "$NAME"; exit 1; fi
echo "RECOVERY TIME: $restore_s s from apply to a healthy cluster"

: > "$DBL_ROOT/.dbl-state/pf.log"
( while true; do kubectl --context "$DBL_CONTEXT" -n "$DBL_NAMESPACE" port-forward "pod/${NAME}-1" "$LPORT:5432" >>"$DBL_ROOT/.dbl-state/pf.log" 2>&1; sleep 1; done ) &
PF=$!
dbl_pg_env rw; export PGPORT="$LPORT"
q() { local o=""; for _ in 1 2 3 4 5 6; do if o="$(psql -Atqc "$1" 2>/dev/null)" && [ -n "$o" ]; then printf '%s' "$o"; return 0; fi; sleep 2; done; return 1; }
if ! q 'select 1' >/dev/null; then echo "FAIL: cannot connect to the recovered cluster"; tail -3 "$DBL_ROOT/.dbl-state/pf.log"; exit 1; fi
query_s=$(( $(date +%s) - t_r0 )); echo "first successful query ${query_s} s after the recovery started"
echo "recovered cluster: $(q "select 'recovery='||pg_is_in_recovery()||' server='||current_setting('server_version')")"
echo "recovered orders: $(q "select count(*)||' rows, md5 '||md5(string_agg(seq||':'||customer||':'||amount_cents, ',' order by seq)) from orders")"

"$GD_PY" scripts/gd3_verify.py .dbl-state/ledger-gd3/ack.log "$TARGET" "$T0" "$EV/verify.json"; vc=$?
echo "--- negative proof: a fabricated acknowledgement before the target must make the verification FAIL ---"
"$GD_PY" scripts/gd3_verify.py .dbl-state/ledger-gd3/ack.log "$TARGET" "$T0" "$EV/verify-tamper.json" --tamper; tc=$?
echo "verify exit: $vc (0 = verified) | tampered exit: $tc (must be 1)"

bring_s=""; back_ok=""
if [ "$vc" -eq 0 ]; then
  t_b0="$(date +%s)"
  dumped=""; for _ in 1 2 3 4; do if pg_dump -t orders --no-owner --no-privileges -f /tmp/dbl-orders.sql 2>"$EV/pgdump.err"; then dumped=1; break; fi; sleep 2; done
  if [ -n "$dumped" ] && ( dbl_pg_env rw; psql -v ON_ERROR_STOP=1 -q -f /tmp/dbl-orders.sql >"$EV/load.txt" 2>&1 ); then
    bring_s=$(( $(date +%s) - t_b0 ))
    want="$(q "select count(*)||' '||md5(string_agg(seq||':'||customer||':'||amount_cents, ',' order by seq)) from orders")"
    got="$( ( dbl_pg_env rw; psql -Atqc "select count(*)||' '||md5(string_agg(seq||':'||customer||':'||amount_cents, ',' order by seq)) from orders" ) )"
    echo "data brought back into the live cluster in ${bring_s} s: restored='${want}' live='${got}'"
    if [ "$want" = "$got" ] && [ -n "$got" ]; then back_ok=1; fi
  else
    echo "FAIL: dump or load did not work; see $EV/pgdump.err and $EV/load.txt"
  fi
  rm -f /tmp/dbl-orders.sql
fi
pkill -P "$PF" 2>/dev/null; kill "$PF" 2>/dev/null; PF=""
kd -n "$DBL_NAMESPACE" delete cluster "$NAME" --wait=true --timeout=120s
d0="$(date +%s)"; left=9
for _ in $(seq 1 24); do left="$(kd -n "$DBL_NAMESPACE" get pods,pvc,jobs --no-headers 2>/dev/null | grep -c "$NAME")"; [ "$left" -eq 0 ] && break; sleep 5; done
echo "cleanup: $left object(s) of $NAME left after $(( $(date +%s) - d0 )) s"
pods_after="$(pods_sig)"
dbl_suspend_check "$mark"; sg=$?
free -m > "$EV/free-after.txt"
"$DBL_ROOT/scripts/check-healthy.sh"

rows_rest="$(jq -r '.restored_rows' "$EV/verify.json" 2>/dev/null || echo 0)"
echo "---- SCORECARD vs scenarios/GD3.md (written before the fault) ----"
echo "replicas copied the drop within seconds (<= 10 s), got ${rep_s:-never}: $([ -n "$rep_s" ] && gd_hit "$rep_s" 0 10 || echo MISS)"
echo "recovered into a NEW cluster; the live cluster's pods were not touched: $([ "$pods_before" = "$pods_after" ] && echo HIT || echo MISS)"
echo "recovery duration 2 to 5 min predicted, got ${restore_s} s: $(gd_hit "$restore_s" 120 300); target 10 min or less: $(gd_hit "$restore_s" 0 600)"
echo "row count and checksum match the ledger up to the target: $([ "$vc" -eq 0 ] && echo "HIT ($rows_rest rows, md5 match)" || echo "MISS (see $EV/verify.json)")"
echo "no time zone mismatch and no early stop: $([ "$vc" -eq 0 ] && echo HIT || echo MISS)"
valid=0; if [ "$sg" -eq 0 ] && [ -n "$ready" ] && [ "$vc" -le 1 ] && [ "$tc" -eq 1 ] && [ "$left" -eq 0 ]; then valid=1; fi
jq -n --arg t0 "$T0" --arg target "$TARGET" --arg name "$NAME" --argjson restore "$restore_s" --argjson query "$query_s" --arg rep "${rep_s:-}" \
  --argjson before "$rows_before" --arg bring "${bring_s:-}" --argjson back "$([ -n "$back_ok" ] && echo true || echo false)" \
  --argjson untouched "$([ "$pods_before" = "$pods_after" ] && echo true || echo false)" --argjson vc "$vc" --argjson tc "$tc" --argjson valid "$valid" \
  --argjson verify "$(cat "$EV/verify.json")" \
  '{gd:"GD3", valid:($valid==1), drop_t0_utc:$t0, recovery_target_utc:$target, recovery_cluster:$name, recovery_apply_to_healthy_seconds:$restore, first_query_seconds:$query,
    replica_saw_drop_after_seconds:$rep, orders_rows_before_drop:$before, verified:($vc==0), tamper_check_failed_as_required:($tc==1),
    data_brought_back_and_matches:$back, bring_back_seconds:$bring, live_pods_untouched:$untouched, verify:$verify}' > "$EV/result.json"
if [ "$valid" -eq 1 ]; then echo "GD3 RESULT: VALID RUN, verification $([ "$vc" -eq 0 ] && echo PASSED || echo FAILED)"; exit 0; fi
echo "GD3 RESULT: INVALID (suspend_guard=$sg ready=${ready:-no} verify=$vc tamper=$tc leftovers=$left)"; exit 1
