#!/usr/bin/env bash
# Stops the background ledger. Usage: ledger-stop.sh NAME
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
name="${1:?usage: ledger-stop.sh NAME}"
dir="$DBL_ROOT/.dbl-state/ledger-$name"
[ -f "$dir.pid" ] || { echo "no pid file for ledger '$name'" >&2; exit 1; }
pid="$(cat "$dir.pid")"
kill -TERM "$pid" 2>/dev/null || true
for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
rm -f "$dir.pid"
tail -1 "$dir.stdout"
