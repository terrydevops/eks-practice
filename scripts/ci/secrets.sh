#!/bin/sh
# Secret scan: the leak gate (scripts/leakcheck.sh) over the whole git history, then a
# test that the gate really blocks each kind of leak.
# Runs inside the gitleaks image -- locally via scripts/security.sh.
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
# The checkout may be owned by another uid than the container's.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

echo "== leak gate: full history =="
CI=1 scripts/leakcheck.sh range --all >"$tmp/log" 2>&1 || { cat "$tmp/log"; exit 1; }
cat "$tmp/log"
grep -Eq '[1-9][0-9]* commits scanned' "$tmp/log" || { echo "FAIL: the history was not scanned" >&2; exit 1; }

echo "== negative tests: each leak must be blocked, by the expected check =="
unset CI
n="$tmp/repo"; git init -q -b main "$n"; git init -q --bare "$tmp/remote.git"; cd "$n"
git config user.name t; git config user.email ''
git remote add origin "$tmp/remote.git"
mkdir -p scripts; cp -R "$repo/scripts/leakcheck.sh" "$repo/scripts/hooks" scripts/; cp "$repo/.gitleaks.toml" .
printf 'BASE_DOMAIN=corp-real.example.net\nADMIN_CIDR=203.0.113.77/32\nDNS_ROLE_ARN=arn:aws:iam::123456789012:role/dns\n' >local.env
echo local.env >.gitignore
git config core.hooksPath scripts/hooks
echo ok >a.txt; git add .
# Fake values below are split so that this file does not trip the scan itself.
git commit -q --no-verify -m base; git push -q --no-verify origin main

try() { # name, expected text, file, content
  mkdir -p "$(dirname "$3")"; printf '%s\n' "$4" >"$3"; git add -f "$3"
  if scripts/leakcheck.sh staged >out 2>&1 || ! grep -q -- "$2" out; then cat out; echo "FAIL: commit not blocked: $1" >&2; exit 1; fi
  # The same leak committed with --no-verify must be stopped at the push.
  git commit -q --no-verify -m x
  if git push -q origin main >out 2>&1 || ! grep -q -- "$2" out; then cat out; echo "FAIL: push not blocked: $1" >&2; exit 1; fi
  if grep -qF -- "$4" out; then echo "FAIL: the value was printed: $1" >&2; exit 1; fi
  git reset -q --hard origin/main; echo "ok: blocked at commit and push: $1"
}
d=0123456789abcdef0
try "GitLab token"       gitlab-pat          a.yaml "token = \"glpat""-x7Kp2mQ9vR4tZ8wN3bYc\""
try "private key"        private-key         a.txt  "$(printf -- '-----BEGIN %s KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7x9Kp2mQ9vR4tZ8wN3bYcLs5\n-----END %s KEY-----' 'RSA PRIVATE' 'RSA PRIVATE')"
try "AWS account ID"     aws-account-id      a.tf   "role = \"arn:aws:iam::9876""54321098:role/x\""
try "AWS resource ID"    aws-resource-id     a.tf   "vpc = \"vpc""-$d\""
try "public IP"          public-ip-allowlist a.yaml "cidr: 8.8.""4.4/32"
try "email address"      email-address       a.md   "someone@""corp-mail.io"
try "local.env value"    "in the changes"    a.yaml "host: grafana.corp-real.example.net"
try "bare allow-list IP" "in the changes"    a.yaml "ip: 203.0.113.77"
try "bare account ID"    "in the changes"    a.yaml "id is 123456789012"
try "key file"           "file type"         certs/tls.key "binary-or-not"
try "kubeconfig"         "file type"         my-kubeconfig.yaml "x-content"
try "env file"           "file type"         prod.env "x-content"
try "tfstate"            "file type"         terraform.tfstate "x-content"

echo ok2 >>a.txt; git add a.txt; git commit -q --no-verify -m "deploy grafana.corp-real.example.net"
if git push -q origin main >out 2>&1 || ! grep -q "commit message" out; then cat out; echo "FAIL: commit message not checked" >&2; exit 1; fi
git reset -q --hard origin/main; echo "ok: blocked at push: commit message"
echo ok2 >>a.txt; git add a.txt; git -c user.email="me@""corp-mail.io" commit -q --no-verify -m x
if git push -q origin main >out 2>&1 || ! grep -q "personal email" out; then cat out; echo "FAIL: commit email not checked" >&2; exit 1; fi
git reset -q --hard origin/main; echo "ok: blocked at push: personal commit email"

echo "== positive test: a clean change passes at commit and push =="
echo "host: __BASE_DOMAIN__" >ok.yaml; git add ok.yaml
# leakcheck directly: the pre-commit hook also needs perl, which this image lacks.
scripts/leakcheck.sh staged >out 2>&1 && git commit -q --no-verify -m "add placeholder" && git push -q origin main >out 2>&1 || { cat out; echo "FAIL: a clean change was blocked" >&2; exit 1; }
echo ok
