#!/usr/bin/env bash
# Scans STAGED changes for secret-looking content. Run before every commit.
set -u
bad=0
files="$(git diff --cached --name-only)"
if echo "$files" | grep -E '(^|/)(\.env(\..*)?|secrets/.*|.*\.pem|.*\.key)$' | grep -v '\.env\.example$'; then
  echo "BLOCKED: secret-like file is staged" >&2; bad=1
fi
added="$(git diff --cached -U0 --no-color | grep -E '^\+' | grep -vE '^\+\+\+' || true)"
patterns=(
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'AKIA[0-9A-Z]{16}'
  'gh[pousr]_[A-Za-z0-9]{30,}'
  "(password|passwd|secret|token|access_key|secret_key)[[:space:]]*[:=][[:space:]]*[\"']?[A-Za-z0-9/+_-]{8,}"
)
for p in "${patterns[@]}"; do
  if echo "$added" | grep -qiE -- "$p"; then
    echo "BLOCKED: staged content matches secret pattern: $p" >&2; bad=1
  fi
done
[ "$bad" -eq 0 ] && echo "check-secrets: clean" || exit 1
