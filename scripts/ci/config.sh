#!/bin/sh
# Misconfiguration scan: Trivy over Terraform, Kubernetes manifests and Helm
# charts; HIGH and CRITICAL fail. Accepted findings live in .trivyignore.yaml with
# a reason and an expiry date (checked by scripts/ci/pins.py).
# Runs inside the Trivy image -- locally via scripts/security.sh.
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)

echo "== trivy config =="
trivy config --quiet --severity HIGH,CRITICAL --ignorefile .trivyignore.yaml \
  --skip-dirs tests --skip-dirs '**/.terraform' \
  --format json --output "$tmp/r.json" --exit-code 1 . && rc=0 || rc=$?
[ -s "$tmp/r.json" ] || { echo "FAIL: trivy produced no report" >&2; exit 1; }
trivy convert --quiet --format table "$tmp/r.json"
[ "$rc" = 0 ] || exit "$rc"
# An empty or unreadable checkout also "passes": check that input was seen.
for t in terraform kubernetes helm; do
  grep -q "\"Type\": \"$t\"" "$tmp/r.json" || { echo "FAIL: trivy saw no $t files" >&2; exit 1; }
done

echo "== negative tests: each fixture must be rejected =="
for f in tests/security/trivy/*; do
  id=$(sed -n 's/^# expect: //p' "$f")
  mkdir "$tmp/case"; cp "$f" "$tmp/case/"
  if trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 "$tmp/case" >"$tmp/neg" 2>&1 \
    || [ -z "$id" ] || ! grep -q "$id" "$tmp/neg"; then
    cat "$tmp/neg"; echo "FAIL: $f was not rejected with $id" >&2; exit 1
  fi
  echo "ok: $f rejected ($id)"; rm -r "$tmp/case"
done
