#!/usr/bin/env bash
# Starts the canary ledger in the background through the rw endpoint. Usage: ledger-start.sh NAME
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
dbl_require_context
name="${1:?usage: ledger-start.sh NAME}"
dir="$DBL_ROOT/.dbl-state/ledger-$name"
[ ! -f "$dir.pid" ] || { echo "REFUSING: ledger '$name' already has a pid file" >&2; exit 1; }
dbl_pg_env rw
mkdir -p "$dir"
nohup "$DBL_ROOT/.venv/bin/python" "$DBL_ROOT/ledger/ledger.py" --out "$dir" --writer "$name" >"$dir.stdout" 2>&1 &
echo $! >"$dir.pid"
echo "ledger '$name' started, pid $(cat "$dir.pid"), out $dir"
