#!/usr/bin/env bash
# Access-path test from the host, plus a 10 s ledger baseline through the rw endpoint.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
PY="$DBL_ROOT/.venv/bin/python"
EV="$DBL_ROOT/evidence/phase-2"
fails=0
check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }

echo "== test-access $(dbl_now_utc) =="
dbl_pg_env rw
echo "rw: $(psql -Atqc "select 'user='||current_user||' recovery='||pg_is_in_recovery()||' max_connections='||current_setting('max_connections')||' server='||current_setting('server_version')")"
check "rw endpoint is the primary" test "$(psql -Atqc 'select pg_is_in_recovery()')" = "f"
check "app user is not a superuser" test "$(psql -Atqc 'select rolsuper from pg_roles where rolname=current_user')" = "f"

dbl_pg_env ro
echo "ro: $(psql -Atqc "select 'user='||current_user||' recovery='||pg_is_in_recovery()")"
check "ro endpoint is a replica" test "$(psql -Atqc 'select pg_is_in_recovery()')" = "t"
msg="$(psql -Atqc 'create table dbl_must_fail(i int)' 2>&1)"; rc=$?
echo "deliberate write through ro -> rc=$rc: $(echo "$msg" | head -1)"
check "write through the ro endpoint is refused" test "$rc" -ne 0

dbl_pg_env rw
"$PY" ledger/ledger.py --init
rm -rf .dbl-state/ledger-baseline
"$PY" ledger/ledger.py --out .dbl-state/ledger-baseline --duration 10 --writer baseline
"$PY" ledger/compare.py --ack .dbl-state/ledger-baseline/ack.log --err .dbl-state/ledger-baseline/err.log --report "$EV/ledger-baseline.json"; rc=$?
check "ledger baseline through rw: compare exit 0" test "$rc" -eq 0
check "ledger baseline: more than 50 acks, 0 lost, no gap" jq -e '.acked_count>50 and .lost_acked_count==0 and .gap_count==0' "$EV/ledger-baseline.json"
dbl_pg_env ro
sleep 1
check "replica sees the ledger rows (replication works end to end)" test "$(psql -Atqc 'select count(*) from ledger')" -gt 50

[ "$fails" -eq 0 ] && echo "ACCESS RESULT: ALL PASS" || echo "ACCESS RESULT: $fails FAILED"
[ "$fails" -eq 0 ]
