#!/usr/bin/env bash
# Installs the real dashboard and proves the checks: a broken JSON is not loaded, a panel without data fails the panel gate.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DBL_ROOT" || exit 1
dbl_require_context
PY="$DBL_ROOT/.venv/bin/python"; G=("$PY" "$DBL_ROOT/scripts/grafana_check.py")
fails=0
check() { local d="$1"; shift; if "$@"; then echo "PASS: $d"; else echo "FAIL: $d"; fails=$((fails + 1)); fi; }
cleanup() { "$DBL_ROOT/scripts/dashboard-cm.sh" delete dbl-dashboard-broken >/dev/null 2>&1; "$DBL_ROOT/scripts/dashboard-cm.sh" delete dbl-dashboard-nodata >/dev/null 2>&1; }
trap cleanup EXIT
if ss -ltn | grep -qE ':25096\b'; then echo "REFUSING: port 25096 already in use" >&2; exit 1; fi
count() { "${G[@]}" search 2>/dev/null | head -1 | sed -E 's/^\[([0-9]+) .*/\1/'; }
wait_dash() {  # uid present|absent secs
  local end=$(( $(date +%s) + $3 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if "${G[@]}" search 2>/dev/null | grep -q "$1 |"; then [ "$2" = present ] && return 0; else [ "$2" = absent ] && return 0; fi
    sleep 8
  done
  return 1
}

echo "== test-dashboard $(dbl_now_utc) =="
uid="$("${G[@]}" datasource-uid)" || { echo "FAIL: no single default prometheus datasource"; exit 1; }
echo "default prometheus datasource uid: $uid (read from the Grafana API)"
base="$(count)"; echo "dashboards before: ${base:-?}"

"$PY" scripts/build_dashboard.py "$uid" dbl-postgres "dbl Postgres reliability" > k8s/dashboard-postgres.json
"$DBL_ROOT/scripts/dashboard-cm.sh" apply dbl-dashboard-postgres dbl-postgres.json k8s/dashboard-postgres.json
check "real dashboard appears in Grafana" wait_dash dbl-postgres present 180
echo "--- panel gate on the REAL dashboard (queries run against Prometheus) ---"
"${G[@]}" panels dbl-postgres; rc=$?
check "every panel of the real dashboard returns data" test "$rc" -eq 0
after_real="$(count)"

echo "--- GATE 1: a ConfigMap with invalid JSON must NOT become a dashboard ---"
printf '{not json' > /tmp/dbl-broken.json
"$DBL_ROOT/scripts/dashboard-cm.sh" apply dbl-dashboard-broken dbl-broken.json /tmp/dbl-broken.json >/dev/null
rm -f /tmp/dbl-broken.json
sleep 60
check "dashboard count unchanged after the broken ConfigMap ($after_real)" test "$(count)" = "$after_real"
"$DBL_ROOT/scripts/dashboard-cm.sh" delete dbl-dashboard-broken >/dev/null

echo "--- GATE 2: a valid dashboard with a panel on a metric that does not exist: loads, but the panel gate must FAIL ---"
"$PY" scripts/build_dashboard.py "$uid" dbl-nodata-probe "dbl probe no data" --nodata > /tmp/dbl-nodata.json
"$DBL_ROOT/scripts/dashboard-cm.sh" apply dbl-dashboard-nodata dbl-nodata.json /tmp/dbl-nodata.json >/dev/null
rm -f /tmp/dbl-nodata.json
check "probe dashboard loads" wait_dash dbl-nodata-probe present 180
"${G[@]}" panels dbl-nodata-probe; rc=$?
check "panel gate FAILS on a panel without data (exit 2)" test "$rc" -eq 2
"$DBL_ROOT/scripts/dashboard-cm.sh" delete dbl-dashboard-nodata >/dev/null
check "probe dashboard disappears after its ConfigMap is deleted" wait_dash dbl-nodata-probe absent 240
check "dashboard count is back to $after_real" test "$(count)" = "$after_real"
"${G[@]}" search

[ "$fails" -eq 0 ] && echo "DASHBOARD RESULT: ALL PASS" || echo "DASHBOARD RESULT: $fails FAILED"
[ "$fails" -eq 0 ]
