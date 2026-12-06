#!/usr/bin/env bash
# Counts, and never prints, how often each generated secret value from .dbl-state appears in the tracked files and in all of Git history.
# Exit 0 = no value anywhere, 1 = at least one hit.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1
bad=0; n=0
for f in .dbl-state/*.env; do
  if [ ! -f "$f" ]; then continue; fi
  bn="$(basename "$f")"
  while IFS='=' read -r k v; do
    if [ "${#v}" -lt 8 ]; then continue; fi
    n=$((n + 1))
    tree="$(git grep -lF -e "$v" -- . 2>/dev/null | wc -l)"
    hist="$(git log --all --oneline -S"$v" 2>/dev/null | wc -l)"
    echo "${bn}:$k tracked_files=$tree history_commits=$hist"
    if [ "$tree" -ne 0 ] || [ "$hist" -ne 0 ]; then bad=1; fi
  done < "$f"
done
echo "values checked: $n"
if [ "$n" -eq 0 ]; then echo "AUDIT FAIL: no secret values found to check (is .dbl-state missing?)"; exit 1; fi
if [ "$bad" -eq 0 ]; then echo "AUDIT PASS: no generated secret value is in the tracked files or in the history"; exit 0; fi
echo "AUDIT FAIL: a generated secret value is in the tracked files or in the history"; exit 1
