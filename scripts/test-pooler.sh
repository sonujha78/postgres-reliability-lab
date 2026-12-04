#!/usr/bin/env bash
# Phase 5 proof: wrong password refused, ledger through the pooler twice (A unchanged, B without prepared statements), read-only client on replicas.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
"$DBL_ROOT/scripts/require-prediction.sh" POOLER || exit 1
PY="$DBL_ROOT/.venv/bin/python"; EV="$DBL_ROOT/evidence/phase-5"
fails=0
check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }

dbl_pg_env pool
echo "via pooler: $(psql -Atqc "select 'user='||current_user||' recovery='||pg_is_in_recovery()" 2>&1 | head -1)"
check "the pooler reaches the primary" test "$(psql -Atqc 'select pg_is_in_recovery()' 2>/dev/null)" = "f"
PGPASSWORD="bad$(openssl rand -hex 8)" psql -Atqc 'select 1' >/tmp/dbl-badpw.txt 2>&1; rc=$?
echo "deliberate wrong password through the pooler -> rc=$rc: $(head -1 /tmp/dbl-badpw.txt | cut -c1-140)"
rm -f /tmp/dbl-badpw.txt
check "wrong password is refused by the pooler" test "$rc" -ne 0

run() {  # label, extra env
  local label="$1" out="$DBL_ROOT/.dbl-state/ledger-pool-$1"
  dbl_pg_env rw; psql -qc 'TRUNCATE ledger' ; "$PY" ledger/ledger.py --init >/dev/null
  rm -rf "$out"
  dbl_pg_env pool
  env "$2" "$PY" ledger/ledger.py --out "$out" --duration 20 --writer "pool-$label" | tail -1
  dbl_pg_env rw
  "$PY" ledger/compare.py --ack "$out/ack.log" --err "$out/err.log" --report "$EV/pooler-run-$label.json" | head -3
  echo "first error lines of run $label:"; head -3 "$out/err.log" 2>/dev/null | cut -c1-220
}
echo "== Run A: ledger unchanged, through the pooler =="; run A "X=1"
echo "== Run B: DBL_NO_PREPARE=1, through the pooler =="; run B "DBL_NO_PREPARE=1"
check "Run A: 0 lost acknowledged writes" jq -e '.lost_acked_count==0' "$EV/pooler-run-A.json"
check "Run B: 0 errors, 0 lost, more than 150 acks" jq -e '.lost_acked_count==0 and (.error_stages|length)==0 and .acked_count>150' "$EV/pooler-run-B.json"

echo "== read-only client on the replicas (ro endpoint) =="
dbl_pg_env ro; sleep 1
check "ro endpoint is a replica and sees the ledger rows" test "$(psql -Atqc "select pg_is_in_recovery()::text||' '||(count(*)>100)::text from ledger" 2>/dev/null)" = "true true"
[ "$fails" -eq 0 ] && echo "POOLER RESULT: ALL PASS" || echo "POOLER RESULT: $fails FAILED"
[ "$fails" -eq 0 ]
