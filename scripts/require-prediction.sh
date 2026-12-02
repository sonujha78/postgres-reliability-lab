#!/usr/bin/env bash
# Drill scripts call this first. Refuses unless scenarios/<GD>.md is committed AND pushed.
set -u
gd="${1:?usage: require-prediction.sh GD1..GD8}"
cd "$(git rev-parse --show-toplevel)" || exit 1
f="scenarios/${gd}.md"
[ -f "$f" ] || { echo "REFUSING: $f is missing" >&2; exit 1; }
git ls-files --error-unmatch "$f" >/dev/null 2>&1 || { echo "REFUSING: $f is not committed" >&2; exit 1; }
git diff --quiet HEAD -- "$f" || { echo "REFUSING: $f has uncommitted changes" >&2; exit 1; }
c="$(git log -1 --format=%H -- "$f")"
git merge-base --is-ancestor "$c" origin/main 2>/dev/null || { echo "REFUSING: $f is committed but not pushed" >&2; exit 1; }
printf 'OK: %s prediction committed %s at %s\n' "$gd" "$(git log -1 --format=%h -- "$f")" "$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ -- "$f")"

