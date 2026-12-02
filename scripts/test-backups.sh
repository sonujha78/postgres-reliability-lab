#!/usr/bin/env bash
# Proves WAL archiving and base backup in the bucket; each gate is also shown failing on purpose.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
fails=0
check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }
count_in_bucket() { "$DBL_ROOT/scripts/objstore-ls.sh" "$1" 2>/dev/null | grep -c "$2" || true; }
wal_ok() { [ "$(count_in_bucket "$1" 'wals/')" -gt 0 ]; }
base_ok() { [ "$(count_in_bucket "$1" 'base/')" -gt 0 ]; }
backup_completed() { [ "$(kd -n "$DBL_NAMESPACE" get backup "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "completed" ]; }

echo "== test-backups $(dbl_now_utc) =="
primary="$(kd -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')"
dbl_pg_env rw
psql -qc 'create table if not exists dbl_wal_noise as select generate_series(1,50000) as i'
kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc 'select pg_switch_wal()'
kd -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- psql -U postgres -Atqc 'select pg_switch_wal()'

seen=""
for _ in $(seq 1 12); do if wal_ok "$DBL_PG_CLUSTER/"; then seen=1; break; fi; sleep 5; done
check "WAL files exist in the bucket under $DBL_PG_CLUSTER/" test -n "$seen"
check "a base backup exists in the bucket under $DBL_PG_CLUSTER/" base_ok "$DBL_PG_CLUSTER/"

wal_ok nosuchserver/; rc=$?
echo "deliberate: WAL gate on a prefix that does not exist -> rc=$rc"
check "WAL gate fails on an empty prefix" test "$rc" -ne 0

name="$(kd -n "$DBL_NAMESPACE" get backup -o json | jq -r '[.items[] | select(.status.phase=="completed")][0].metadata.name // empty')"
echo "completed backup: ${name:-NONE}"
check "a backup resource is in phase completed" test -n "$name"
if [ -n "$name" ]; then check "backup_completed gate passes for the real backup" backup_completed "$name"; fi
backup_completed no-such-backup; rc=$?
echo "deliberate: backup gate on a backup that does not exist -> rc=$rc"
check "backup gate fails for a missing backup" test "$rc" -ne 0

echo "--- bucket layout (first 12 lines) ---"
"$DBL_ROOT/scripts/objstore-ls.sh" "$DBL_PG_CLUSTER/" | head -12
echo "--- object counts: wals=$(count_in_bucket "$DBL_PG_CLUSTER/" 'wals/') base=$(count_in_bucket "$DBL_PG_CLUSTER/" 'base/')"
echo "--- backup status keys ---"
kd -n "$DBL_NAMESPACE" get backup -o json | jq -r '.items[0].status | keys | join(" ")'
echo "--- continuous backup section of cnpg status ---"
kubectl --context "$DBL_CONTEXT" cnpg status "$DBL_PG_CLUSTER" -n "$DBL_NAMESPACE" 2>&1 | sed -n '/Continuous Backup/,/Streaming Replication/p' | head -14
psql -qc 'drop table if exists dbl_wal_noise'

[ "$fails" -eq 0 ] && echo "BACKUP TEST RESULT: ALL PASS" || echo "BACKUP TEST RESULT: $fails FAILED"
[ "$fails" -eq 0 ]
