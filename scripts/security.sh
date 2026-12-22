#!/usr/bin/env bash
# The security checks; CI (.github/workflows/ci.yml) runs this same script.
#   scripts/security.sh                 all checks, in parallel
#   scripts/security.sh pins config     only these
# Checks: secrets config manifests pins terraform. Needs Docker.
set -euo pipefail
cd "$(dirname "$0")/.."

run() {
  local cmd image
  # Pinned by digest (checked by scripts/ci/pins.py).
  case "$1" in
    secrets)
      image=ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
      cmd="sh scripts/ci/secrets.sh" ;;
    config)
      image=ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
      cmd="sh scripts/ci/config.sh" ;;
    manifests)
      image=alpine/k8s:1.34.13@sha256:4011c68d73de6803987509ad1ab9520124a27e31484e3f0e45f95a74ecac7a45
      cmd="bash scripts/ci/manifests.sh" ;;
    pins)
      image=alpine/k8s:1.34.13@sha256:4011c68d73de6803987509ad1ab9520124a27e31484e3f0e45f95a74ecac7a45
      cmd="python3 scripts/ci/pins.py" ;;
    terraform)
      image=hashicorp/terraform:1.9.8@sha256:18f9986038bbaf02cf49db9c09261c778161c51dcc7fb7e355ae8938459428cd
      cmd="sh scripts/ci/terraform.sh" ;;
    *) echo "unknown check: $1" >&2; return 2 ;;
  esac
  docker run --rm --entrypoint sh -v "$PWD:/repo:ro" -w /repo "$image" -c "$cmd"
}

[ $# -gt 0 ] || set -- secrets config manifests pins terraform
logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
pids=()
for c in "$@"; do run "$c" >"$logs/$c" 2>&1 & pids+=($!); done
failed=""; i=0
for c in "$@"; do
  if wait "${pids[$i]}"; then r=ok; else r=FAILED; failed="$failed $c"; fi
  echo "######## $c: $r"; cat "$logs/$c"; echo; i=$((i + 1))
done
[ -z "$failed" ] || { echo "FAILED:$failed"; exit 1; }
echo "all checks passed"
