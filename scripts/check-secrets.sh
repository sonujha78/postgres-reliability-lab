#!/usr/bin/env bash
# Scans STAGED changes for secrets, two layers:
#  1. generic patterns (private keys, cloud key ids, token shapes, assignments)
#  2. exact values: every value in .dbl-state/*.env must not appear in any added line
# A line carrying the dbl-scan-ignore marker skips layer 1 only. Layer 2 can never be skipped.
set -u
cd "$(git rev-parse --show-toplevel)" || exit 1
bad=0
files="$(git diff --cached --name-only)"
if echo "$files" | grep -E '(^|/)(\.env(\..*)?|secrets/.*|.*\.pem|.*\.key)$' | grep -v '\.env\.example$'; then
  echo "BLOCKED: secret-like file is staged" >&2; bad=1
fi
added="$(git diff --cached -U0 --no-color | grep -E '^\+' | grep -vE '^\+\+\+' || true)"
scan="$(printf '%s\n' "$added" | grep -v 'dbl-scan-ignore' || true)"
ignored="$(printf '%s\n' "$added" | grep -c 'dbl-scan-ignore' || true)"
patterns=(
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'AKIA[0-9A-Z]{16}'
  'gh[pousr]_[A-Za-z0-9]{30,}'
  "(password|passwd|secret|token|access_key|secret_key)[[:space:]]*[:=][[:space:]]*[\"']?[A-Za-z0-9/+_-]{8,}"
)
for p in "${patterns[@]}"; do
  if printf '%s\n' "$scan" | grep -qiE -- "$p"; then
    echo "BLOCKED: staged content matches secret pattern: $p" >&2; bad=1
  fi
done
vals="$(mktemp)"; trap 'rm -f "$vals"' EXIT
for f in .dbl-state/*.env; do
  if [ -f "$f" ]; then sed -E 's/^[^=]*=//' "$f" | awk 'length($0) >= 8'; fi
done > "$vals"
if [ -s "$vals" ] && printf '%s\n' "$added" | grep -qF -f "$vals"; then
  echo "BLOCKED: a real secret value from .dbl-state is in staged content" >&2; bad=1
fi
if [ "$bad" -eq 0 ]; then echo "check-secrets: clean (layer-1 lines skipped by marker: $ignored)"; else exit 1; fi
