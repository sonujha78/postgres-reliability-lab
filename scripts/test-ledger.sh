#!/usr/bin/env bash
# Self-test of the canary ledger against a throwaway Postgres container.
# Docker only: this script never calls kubectl. Its guard is the dbl- container name and a free port.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1

NAME=dbl-ledger-test
PORT=25098
IMAGE=postgres:17-alpine
PY="$DBL_ROOT/.venv/bin/python"
OUT="$DBL_ROOT/.dbl-state/ledger-test"
EV="$DBL_ROOT/evidence/phase-2"
fails=0
LEDGER_PID=""

case "$NAME" in dbl-*) ;; *) echo "REFUSING: container name must start with dbl-" >&2; exit 1 ;; esac
if ss -ltn | grep -qE ":${PORT}\b"; then echo "REFUSING: port $PORT already in use" >&2; exit 1; fi

cleanup() {
  if [ -n "$LEDGER_PID" ]; then kill "$LEDGER_PID" 2>/dev/null; fi
  docker rm -fv "$NAME" >/dev/null 2>&1
}
trap cleanup EXIT

check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }
jqc() { jq -e "$1" "$2" >/dev/null; }
wait_db() { local _; for _ in $(seq 1 60); do psql -Atqc 'select 1' >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
start_ledger() { "$PY" ledger/ledger.py --out "$1" --writer selftest >"$1.stdout" 2>&1 & LEDGER_PID=$!; }
stop_ledger() { kill -TERM "$LEDGER_PID" 2>/dev/null; wait "$LEDGER_PID" 2>/dev/null; LEDGER_PID=""; }

rm -rf "$OUT"; mkdir -p "$OUT" "$EV"
docker rm -fv "$NAME" >/dev/null 2>&1
POSTGRES_PASSWORD="$(openssl rand -hex 16)"; export POSTGRES_PASSWORD
export PGHOST=127.0.0.1 PGPORT="$PORT" PGUSER=postgres PGPASSWORD="$POSTGRES_PASSWORD" PGDATABASE=postgres PGCONNECT_TIMEOUT=2

echo "== ledger self-test, $(dbl_now_utc) =="
docker run -d --name "$NAME" -p "127.0.0.1:${PORT}:5432" -e POSTGRES_PASSWORD "$IMAGE" >/dev/null || { echo "FAIL: container did not start"; exit 1; }
wait_db || { echo "FAIL: database never became ready"; exit 1; }
echo "server_version=$(psql -Atqc 'show server_version')  image=$IMAGE"
"$PY" ledger/ledger.py --init

echo; echo "== Test A: crash the database (docker kill, then start) while the ledger writes =="
start_ledger "$OUT/a"
sleep 6
echo "$(date -u +%H:%M:%S)Z killing $NAME"
docker kill "$NAME" >/dev/null
sleep 3
docker start "$NAME" >/dev/null
wait_db || { echo "FAIL: database did not come back"; fails=$((fails + 1)); }
sleep 6
stop_ledger
"$PY" ledger/compare.py --ack "$OUT/a/ack.log" --err "$OUT/a/err.log" --report "$EV/selftest-A-crash.json"; rc=$?
check "A: compare exits 0 (no acknowledged write lost)" test "$rc" -eq 0
check "A: 0 lost, at least one write gap seen, more than 40 acks" jqc '.lost_acked_count==0 and .gap_count>=1 and .acked_count>40' "$EV/selftest-A-crash.json"

echo; echo "== Test B: delete rows on purpose, compare MUST fail =="
n="$(psql -Atqc "WITH d AS (DELETE FROM ledger WHERE seq % 25 = 0 RETURNING 1) SELECT count(*) FROM d")"
echo "deleted $n rows"
"$PY" ledger/compare.py --ack "$OUT/a/ack.log" --err "$OUT/a/err.log" --report "$EV/selftest-B-deliberate-loss.json"; rc=$?
check "B: compare exits 1 when acknowledged rows are missing" test "$rc" -eq 1
check "B: lost count equals the $n deleted rows" jqc ".lost_acked_count==$n and $n>0" "$EV/selftest-B-deliberate-loss.json"

echo; echo "== Test C: rows rejected at COMMIT must never be acknowledged =="
psql -v ON_ERROR_STOP=1 -q <<'SQL'
TRUNCATE ledger;
CREATE FUNCTION dbl_reject_tenth() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF NEW.seq % 10 = 0 THEN RAISE EXCEPTION 'dbl selftest: rejected at commit'; END IF;
  RETURN NULL;
END $fn$;
CREATE CONSTRAINT TRIGGER dbl_reject_tenth_trg AFTER INSERT ON ledger
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION dbl_reject_tenth();
SQL
"$PY" ledger/ledger.py --out "$OUT/c" --duration 8 --writer selftest
tenth="$(awk -F, '$1 % 10 == 0 {n++} END {print n+0}' "$OUT/c/ack.log")"
commit_errs="$(grep -c ',commit,' "$OUT/c/err.log" || true)"
echo "acked seq divisible by 10: $tenth | errors at commit stage: $commit_errs"
check "C: no rejected seq was acknowledged" test "$tenth" -eq 0
check "C: rejections were seen at the commit stage" test "$commit_errs" -ge 1
"$PY" ledger/compare.py --ack "$OUT/c/ack.log" --err "$OUT/c/err.log" --report "$EV/selftest-C-commit-reject.json"; rc=$?
check "C: compare exits 0" test "$rc" -eq 0
check "C: 0 lost and some acks exist" jqc '.lost_acked_count==0 and .acked_count>20' "$EV/selftest-C-commit-reject.json"

echo; if [ "$fails" -eq 0 ]; then echo "SELFTEST RESULT: ALL PASS"; else echo "SELFTEST RESULT: $fails FAILED"; fi
[ "$fails" -eq 0 ]
