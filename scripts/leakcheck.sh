#!/bin/sh
# Leak gate for this PUBLIC repo. Never prints the value it found.
#   scripts/leakcheck.sh staged                what `git commit` would record
#   scripts/leakcheck.sh range <rev args...>   commits, e.g. origin/main..HEAD or --all
# Checks: file names that hold credentials, real values from local.env (content, file
# names, commit messages), commit email addresses, and gitleaks (.gitleaks.toml).
# With CI=1 the local.env and email checks are skipped: CI has no real values, and it
# scans the whole history, where what is already public cannot be taken back.
set -eu
top=$(git rev-parse --show-toplevel); cd "$top"
mode=${1:-}; [ $# -gt 0 ] && shift
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail=0
block() { echo "LEAK GATE: $1" >&2; fail=1; }

case "$mode" in
  staged)
    git -c core.quotePath=false diff --cached --name-only --no-renames --diff-filter=ACMT >"$tmp/names"
    git diff --cached -U0 --no-color --no-ext-diff --no-renames --text >"$tmp/patch"
    : >"$tmp/msgs"; : >"$tmp/emails" ;;
  range)
    [ $# -gt 0 ] || { echo "range needs revisions" >&2; exit 2; }
    git -c core.quotePath=false log --format= --name-only --no-renames -m --diff-filter=ACMT "$@" -- >"$tmp/names"
    git log --format= -p -m -U0 --no-color --no-ext-diff --no-renames --text "$@" -- >"$tmp/patch"
    git log --format=%B "$@" -- >"$tmp/msgs"
    git log --format='%h %ae%n%h %ce' "$@" -- >"$tmp/emails" ;;
  *) echo "usage: leakcheck.sh staged | range <rev args...>" >&2; exit 2 ;;
esac

# 1. Files that hold credentials or state, whatever is inside (gitleaks skips binaries).
sort -u "$tmp/names" | grep -Ei '(^|/)([^/]*\.env|\.env\.[^/]*|[^/]*\.(pem|key|p12|pfx|p8|jks|keystore|kdbx|ovpn|ppk|tfstate|tfstate\.[^/]*|tfvars|tfvars\.json|tfplan)|[^/]*kubeconfig[^/]*|id_(rsa|dsa|ecdsa|ed25519)|credentials|\.netrc|\.npmrc|\.pypirc|\.dockerconfigjson)$' >"$tmp/badnames" || true
if [ -s "$tmp/badnames" ]; then sed 's/^/  /' "$tmp/badnames" >&2; block "file type that can hold credentials"; fi

# 2. Real values from local.env, plus the bare IP and account IDs inside them.
if [ -n "${CI:-}" ]; then
  :
elif [ -f local.env ]; then
  ( umask 077
    grep -vE '^[[:space:]]*(#|$)' local.env | cut -d= -f2- | grep -E '.{4,}' >"$tmp/vals" || true
    { cat "$tmp/vals"; sed -n 's#/32$##p' "$tmp/vals"; grep -oE '[0-9]{12}' "$tmp/vals" || true; } | sort -u >"$tmp/pats" )
  if [ -s "$tmp/pats" ]; then
    LC_ALL=C sed -n '/^+/p' "$tmp/patch" | grep -qF -f "$tmp/pats" && block "a real value from local.env is in the changes (run scripts/setup-local.sh, then re-stage)"
    grep -qF -f "$tmp/pats" "$tmp/names" && block "a real value from local.env is in a file name"
    grep -qF -f "$tmp/pats" "$tmp/msgs" && block "a real value from local.env is in a commit message"
  fi
else
  echo "leakcheck: no local.env, so real values are only caught by pattern" >&2
fi

# 3. Commit metadata is public too: no personal address.
[ -n "${CI:-}" ] && : >"$tmp/emails"
awk 'NF > 1 && $2 !~ /(^|[@.])noreply(\.github\.com)?$|@users\.noreply\.github\.com$|^noreply@github\.com$/ { print "  commit " $1 }' "$tmp/emails" | sort -u >"$tmp/bademail"
if [ -s "$tmp/bademail" ]; then cat "$tmp/bademail" >&2; block "personal email address as commit author or committer"; fi

# 4. Keys, tokens, private keys, and the patterns in .gitleaks.toml.
command -v gitleaks >/dev/null || { echo "LEAK GATE: gitleaks not found (brew install gitleaks)" >&2; exit 1; }
if [ "$mode" = staged ]; then set -- --staged; else set -- --log-opts="-m $*"; fi
show() { grep -vE '^(Author|Email):' "$1" >&2 || true; } # gitleaks prints the commit author
gitleaks git "$@" --config "$top/.gitleaks.toml" --redact -v --no-banner --no-color --exit-code 1 "$top" >"$tmp/gl" 2>&1 || { show "$tmp/gl"; block "gitleaks"; }
# gitleaks exits 0 when git itself fails, having scanned nothing.
if grep -q ' ERR ' "$tmp/gl"; then show "$tmp/gl"; block "gitleaks did not run"; fi
# Commit messages are outside a git scan.
if [ -s "$tmp/msgs" ]; then
  gitleaks stdin --config "$top/.gitleaks.toml" --redact -v --no-banner --no-color --exit-code 1 <"$tmp/msgs" >"$tmp/gm" 2>&1 || { show "$tmp/gm"; block "gitleaks: commit message"; }
fi
grep 'commits scanned' "$tmp/gl" || true
[ "$fail" = 0 ] || { echo "Blocked. This repo is public: anything pushed must be treated as leaked." >&2; exit 1; }
