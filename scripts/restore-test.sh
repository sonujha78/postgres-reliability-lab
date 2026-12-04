#!/usr/bin/env bash
# Restores the latest backup + WAL into a NEW cluster (never in place), measures it and compares with the ledger.
# Usage: restore-test.sh NAME [targetTime-RFC3339-with-timezone]
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
NAME="${1:?usage: restore-test.sh NAME [targetTime]}"
TARGET="${2:-}"
PY="$DBL_ROOT/.venv/bin/python"
EV="$DBL_ROOT/evidence/phase-3"
LPORT=25097
PF=""
trap '[ -z "$PF" ] || { pkill -P "$PF" 2>/dev/null; kill "$PF" 2>/dev/null; }' EXIT

case "$NAME" in dbl*) ;; *) echo "REFUSING: restore target name must start with dbl" >&2; exit 1 ;; esac
if [ "$NAME" = "$DBL_PG_CLUSTER" ]; then echo "REFUSING: never restore over the live cluster $DBL_PG_CLUSTER (restores go to a NEW cluster)" >&2; exit 1; fi
if kd -n "$DBL_NAMESPACE" get cluster "$NAME" >/dev/null 2>&1; then echo "REFUSING: cluster $NAME already exists" >&2; exit 1; fi
if ss -ltn | grep -qE ":${LPORT}\b"; then echo "REFUSING: port $LPORT already in use" >&2; exit 1; fi

# schema gate: the fields this YAML uses must exist in the CRD (parameters is a free map, checked against the docs)
has_field() { local t; t="$(kubectl --context "$DBL_CONTEXT" explain "$1" 2>/dev/null)"; grep -qE "^  $2[[:space:]]+<" <<<"$t"; }
for pair in "cluster.spec.externalClusters.plugin:name" "cluster.spec.externalClusters.plugin:parameters" \
            "cluster.spec.bootstrap.recovery:source" "cluster.spec.bootstrap.recovery:secret" \
            "cluster.spec.bootstrap.recovery:recoveryTarget" "cluster.spec.bootstrap.recovery.recoveryTarget:targetTime"; do
  has_field "${pair%%:*}" "${pair##*:}" || { echo "REFUSING: CRD has no field ${pair##*:} under ${pair%%:*}" >&2; exit 1; }
done
echo "schema gate: all recovery fields exist in the CRD"

"$DBL_ROOT/scripts/check-healthy.sh" || { echo "REFUSING: source cluster is not healthy" >&2; exit 1; }

# make the archive current, then fingerprint the source
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc 'select pg_switch_wal()' >/dev/null
kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc 'select pg_switch_wal()' >/dev/null
sleep 20
dbl_pg_env rw
SUMQ="select count(*)||' '||coalesce(md5(string_agg(seq::text, ',' order by seq)), 'empty') from ledger"
src_sum="$(psql -Atqc "$SUMQ")"
echo "source ledger fingerprint (rows md5): $src_sum"

TARGET_YAML=""
if [ -n "$TARGET" ]; then TARGET_YAML="      recoveryTarget:
        targetTime: \"$TARGET\""; fi
YAML="$EV/restore-$NAME.yaml"
cat > "$YAML" <<YEOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $NAME
  namespace: $DBL_NAMESPACE
spec:
  description: "throwaway restore of $DBL_PG_CLUSTER, archiving deliberately OFF"
  instances: 1
  enableSuperuserAccess: false
  bootstrap:
    recovery:
      source: dbl-origin
      database: dblapp
      owner: dbl_app
      secret:
        name: dbl-app-creds
$TARGET_YAML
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

echo "restore started at $(dbl_now_utc) target='${TARGET:-latest}'"
t0="$(date +%s)"
kd apply -f "$YAML" || { echo "FAIL: apply was rejected" >&2; exit 1; }
ready=""; i=0
while [ "$i" -lt 90 ]; do
  r="$(kd -n "$DBL_NAMESPACE" get cluster "$NAME" -o jsonpath='{.status.readyInstances}' 2>/dev/null || true)"
  ph="$(kd -n "$DBL_NAMESPACE" get cluster "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [ $((i % 3)) -eq 0 ]; then echo "$(date -u +%H:%M:%SZ) phase='${ph}' ready='${r}'"; fi
  if [ "$r" = "1" ] && [ "$ph" = "Cluster in healthy state" ]; then ready=1; break; fi
  i=$((i + 1)); sleep 10
done
t1="$(date +%s)"; dur=$((t1 - t0))
if [ -z "$ready" ]; then
  echo "FAIL: restored cluster not healthy after $dur s; left in place for inspection" >&2
  kd -n "$DBL_NAMESPACE" get pods | grep "$NAME" >&2
  for p in $(kd -n "$DBL_NAMESPACE" get pods -o name | grep "$NAME" | head -3); do echo "--- logs $p" >&2; kd -n "$DBL_NAMESPACE" logs "$p" --all-containers --tail=12 2>&1 | cut -c1-240 >&2; done
  exit 1
fi
echo "RESTORE WALL CLOCK: $dur s (apply to healthy, 1 instance, lab dataset)"
echo "restart counts of ${NAME}-1: $(kd -n "$DBL_NAMESPACE" get pod "${NAME}-1" -o jsonpath='{range .status.containerStatuses[*]}{.name}={.restartCount} {end}')"

: > "$DBL_ROOT/.dbl-state/pf.log"
( while true; do kubectl --context "$DBL_CONTEXT" -n "$DBL_NAMESPACE" port-forward "pod/${NAME}-1" "$LPORT:5432" >>"$DBL_ROOT/.dbl-state/pf.log" 2>&1; sleep 1; done ) &
PF=$!
dbl_pg_env rw
export PGPORT="$LPORT"
q() { local o=""; for _ in 1 2 3 4 5 6; do if o="$(psql -Atqc "$1" 2>/dev/null)" && [ -n "$o" ]; then printf '%s' "$o"; return 0; fi; sleep 2; done; return 1; }
up=""; for _ in $(seq 1 20); do if psql -Atqc 'select 1' >/dev/null 2>&1; then up=1; break; fi; sleep 1; done
if [ -z "$up" ]; then echo "FAIL: cannot connect to the restored cluster" >&2; tail -5 "$DBL_ROOT/.dbl-state/pf.log" >&2; exit 1; fi
echo "restored: $(q "select 'user='||current_user||' recovery='||pg_is_in_recovery()||' server='||current_setting('server_version')")"
dst_sum="$(q "$SUMQ")"
echo "restored ledger fingerprint (rows md5): $dst_sum"

fails=0
if [ "$src_sum" = "$dst_sum" ]; then echo "PASS: row count and checksum of the ledger match the source"; else echo "FAIL: fingerprints differ"; fails=$((fails + 1)); fi
for _ in 1 2 3; do "$PY" ledger/compare.py --ack .dbl-state/ledger-backup-setup/ack.log --err .dbl-state/ledger-backup-setup/err.log --report "$EV/restore-$NAME-compare.json"; rc=$?; if [ "$rc" -ne 2 ]; then break; fi; sleep 3; done
if [ "$rc" -eq 0 ]; then echo "PASS: ack file vs restored table, 0 lost acknowledged writes"; else echo "FAIL: compare exit $rc"; fails=$((fails + 1)); fi

echo "--- negative proof: a fabricated acknowledgement must be reported as lost ---"
cp .dbl-state/ledger-backup-setup/ack.log /tmp/dbl-ack-tampered.log
echo "999999999,2026-12-02T00:00:00.000000Z" >> /tmp/dbl-ack-tampered.log
for _ in 1 2 3 4; do "$PY" ledger/compare.py --ack /tmp/dbl-ack-tampered.log --report /tmp/dbl-tamper.json; trc=$?; if [ "$trc" -ne 2 ]; then break; fi; sleep 3; done
rm -f /tmp/dbl-ack-tampered.log /tmp/dbl-tamper.json
if [ "$trc" -eq 1 ]; then echo "PASS: tampered ack file made compare exit 1"; else echo "FAIL: tampered ack file was not detected (exit $trc)"; fails=$((fails + 1)); fi

echo "--- port-forward log, last lines ---"; tail -5 "$DBL_ROOT/.dbl-state/pf.log"
pkill -P "$PF" 2>/dev/null; kill "$PF" 2>/dev/null; PF=""
jq -n --arg name "$NAME" --arg target "${TARGET:-latest}" --argjson secs "$dur" --arg src "$src_sum" --arg dst "$dst_sum" --arg at "$(dbl_now_utc)" \
  '{restored_cluster:$name, target:$target, restore_wall_clock_seconds:$secs, instances:1, source_fingerprint:$src, restored_fingerprint:$dst, finished_utc:$at}' > "$EV/restore-$NAME-result.json"

kd -n "$DBL_NAMESPACE" delete cluster "$NAME" --wait=true --timeout=120s
d0="$(date +%s)"; left=9
for _ in $(seq 1 24); do
  left="$(kd -n "$DBL_NAMESPACE" get pods,pvc,jobs --no-headers 2>/dev/null | grep -c "$NAME")"
  if [ "$left" -eq 0 ]; then break; fi
  sleep 5
done
echo "cleanup: $left object(s) of $NAME left after $(( $(date +%s) - d0 )) s"
if [ "$left" -ne 0 ]; then kd -n "$DBL_NAMESPACE" get pods,pvc,jobs --no-headers 2>/dev/null | grep "$NAME"; fails=$((fails + 1)); fi
"$DBL_ROOT/scripts/check-healthy.sh" || fails=$((fails + 1))
if [ "$fails" -eq 0 ]; then echo "RESTORE RESULT: ALL PASS"; else echo "RESTORE RESULT: $fails FAILED"; fi
[ "$fails" -eq 0 ]
