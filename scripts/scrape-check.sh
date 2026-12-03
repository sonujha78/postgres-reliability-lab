#!/usr/bin/env bash
# Gate: Prometheus must see the expected number of healthy dblcluster targets.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
expect="${DBL_EXPECT_TARGETS:-3}"
tries="${DBL_SCRAPE_TRIES:-18}"
got=""
for _ in $(seq 1 "$tries"); do
  got="$("$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/scripts/promq.py" 'count(up{namespace="dbl-data",pod=~"dblcluster-[0-9]+"} == 1)' --max 1 2>/dev/null | awk '/ = /{print $NF}' | tail -1)"
  if [ "$got" = "$expect" ]; then break; fi
  sleep 10
done
if [ "$got" = "$expect" ]; then echo "SCRAPE GATE PASS: $got healthy dblcluster targets"; exit 0; fi
echo "SCRAPE GATE FAIL: expected $expect healthy targets, got '${got:-none}'"; exit 1
