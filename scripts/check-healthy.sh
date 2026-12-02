#!/usr/bin/env bash
# Gate: 1 primary + N-1 streaming replicas, all ready. Exit 0 = healthy, 1 = not healthy (reasons printed).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
want="${DBL_EXPECT_INSTANCES:-3}"
want_stream=$((want - 1))

st="$(kd --request-timeout=10s -n "$DBL_NAMESPACE" get cluster "$DBL_PG_CLUSTER" -o json 2>/dev/null)" \
  || { echo "GATE FAIL: cannot read cluster $DBL_PG_CLUSTER"; exit 1; }
phase="$(jq -r '.status.phase // "?"' <<<"$st")"
ready="$(jq -r '.status.readyInstances // 0' <<<"$st")"
inst="$(jq -r '.status.instances // 0' <<<"$st")"
primary="$(jq -r '.status.currentPrimary // ""' <<<"$st")"
target="$(jq -r '.status.targetPrimary // ""' <<<"$st")"

reasons=()
[ "$phase" = "Cluster in healthy state" ] || reasons+=("phase='$phase'")
{ [ "$ready" = "$want" ] && [ "$inst" = "$want" ]; } || reasons+=("ready=$ready instances=$inst want=$want")
{ [ -n "$primary" ] && [ "$primary" = "$target" ]; } || reasons+=("primary='$primary' target='$target'")
streaming=""
if [ -n "$primary" ]; then
  streaming="$(kd --request-timeout=10s -n "$DBL_NAMESPACE" exec "$primary" -c postgres -- \
    psql -U postgres -Atqc "select count(*) from pg_stat_replication where state='streaming'" 2>/dev/null | tr -d '[:space:]')"
fi
[ "$streaming" = "$want_stream" ] || reasons+=("streaming=${streaming:-?} want=$want_stream")

if [ "${#reasons[@]}" -eq 0 ]; then
  echo "GATE PASS: primary=$primary ready=$ready/$want streaming=$streaming"
  exit 0
fi
echo "GATE FAIL: ${reasons[*]}"
exit 1
