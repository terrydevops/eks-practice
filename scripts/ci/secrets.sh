#!/bin/sh
# Secret scan: gitleaks (default rules) over the whole git history.
# Runs inside the gitleaks image -- locally via scripts/security.sh.
set -eu
cd "$(dirname "$0")/../.."
# The checkout may be owned by another uid than the container's.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
tmp=$(mktemp -d)

echo "== gitleaks: full history =="
gitleaks git --redact --no-banner --no-color --exit-code 1 . >"$tmp/log" 2>&1 && rc=0 || rc=$?
cat "$tmp/log"
[ "$rc" = 0 ] || exit "$rc"
# gitleaks exits 0 when git itself fails, having scanned nothing.
if grep -q ' ERR ' "$tmp/log" || ! grep -Eq '[1-9][0-9]* commits scanned' "$tmp/log"; then
  echo "FAIL: gitleaks did not scan the history" >&2; exit 1
fi

echo "== negative test: a committed token must be caught =="
git init -q "$tmp/repo"
# Fake token, split so that this file does not trip the scan itself.
printf 'token = "%s%s"\n' 'glpat-' 'x7Kp2mQ9vR4tZ8wN3bYc' >"$tmp/repo/leak.txt"
git -C "$tmp/repo" add leak.txt
git -C "$tmp/repo" -c user.name=t -c user.email=t@example.invalid commit -q -m leak
if gitleaks git --redact --no-banner --no-color -v --exit-code 1 "$tmp/repo" >"$tmp/neg" 2>&1 \
  || ! grep -q 'gitlab-pat' "$tmp/neg"; then
  cat "$tmp/neg"; echo "FAIL: the fake token was not reported" >&2; exit 1
fi
echo "ok: rejected (gitlab-pat)"
