#!/usr/bin/env bash
# Proves the healthy-gate: positive, forced mismatch, and a REAL fault (force-delete a replica under ledger load).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
EV="$DBL_ROOT/evidence/phase-2"
fails=0
check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }
now() { date +%s; }

echo "== test-gate $(dbl_now_utc) =="
"$DBL_ROOT/scripts/check-healthy.sh"; rc=$?
check "gate PASSES on the healthy cluster" test "$rc" -eq 0

DBL_EXPECT_INSTANCES=4 "$DBL_ROOT/scripts/check-healthy.sh"; rc=$?
check "gate FAILS when 4 instances are expected (forced mismatch)" test "$rc" -eq 1

"$DBL_ROOT/scripts/ledger-start.sh" gate-test
sleep 5
victim="$(kd -n "$DBL_NAMESPACE" get pods -l cnpg.io/instanceRole=replica -o name | head -1 | cut -d/ -f2)"
echo "REAL FAULT: force-deleting replica $victim at $(dbl_now_utc)"
t0="$(now)"
kd -n "$DBL_NAMESPACE" delete pod "$victim" --grace-period=0 --force --wait=false 2>&1 | grep -v 'Warning' || true

seen_fail=""
for _ in $(seq 1 40); do
  if ! "$DBL_ROOT/scripts/check-healthy.sh" >/tmp/dbl-gate-line.txt 2>&1; then seen_fail="$(now)"; cat /tmp/dbl-gate-line.txt; break; fi
  sleep 1
done
check "gate FAILED after the replica was killed" test -n "$seen_fail"
[ -z "$seen_fail" ] || echo "gate noticed after $((seen_fail - t0)) s"

recovered=""
for _ in $(seq 1 120); do
  if "$DBL_ROOT/scripts/check-healthy.sh" >/tmp/dbl-gate-line.txt 2>&1; then recovered="$(now)"; cat /tmp/dbl-gate-line.txt; break; fi
  sleep 3
done
check "gate PASSES again after the replica came back" test -n "$recovered"
[ -z "$recovered" ] || echo "replica back and streaming after $((recovered - t0)) s"

sleep 3
"$DBL_ROOT/scripts/ledger-stop.sh" gate-test
dbl_pg_env rw
"$DBL_ROOT/.venv/bin/python" ledger/compare.py --ack .dbl-state/ledger-gate-test/ack.log \
  --err .dbl-state/ledger-gate-test/err.log --report "$EV/gate-test-ledger.json"; rc=$?
check "ledger during replica loss: compare exit 0" test "$rc" -eq 0
check "ledger during replica loss: 0 lost, no gap above 1 s" jq -e '.lost_acked_count==0 and .gap_count==0 and .acked_count>50' "$EV/gate-test-ledger.json"

[ "$fails" -eq 0 ] && echo "GATE TEST RESULT: ALL PASS" || echo "GATE TEST RESULT: $fails FAILED"
[ "$fails" -eq 0 ]
