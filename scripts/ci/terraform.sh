#!/bin/sh
# Terraform: fmt + per-layer validate, installing exactly the provider builds in
# each .terraform.lock.hcl (-lockfile=readonly). No AWS access, no backend.
# Runs inside the Terraform image -- locally via scripts/security.sh.
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
terraform fmt -check -recursive v2/

# Work on a copy, so nothing is written to the checkout.
cp -R v2 "$tmp/v2"
find "$tmp/v2" -type d -name .terraform -prune -exec rm -rf {} +
sh scripts/ci/example-values.sh "$tmp/v2"
export TF_IN_AUTOMATION=1
# After changing a provider version, record the hashes of every platform we use:
#   terraform providers lock -platform=linux_amd64 -platform=linux_arm64 \
#     -platform=darwin_arm64 -platform=darwin_amd64
layers="ci envs/nonprod/network envs/nonprod/cluster envs/nonprod/gitops"
validate() {
  terraform -chdir="$tmp/v2/$1" init -backend=false -input=false -lockfile=readonly -no-color >"$2" 2>&1 \
    && terraform -chdir="$tmp/v2/$1" validate -no-color >>"$2" 2>&1 && touch "$2.ok"
}
for d in $layers; do validate "$d" "$tmp/$(echo "$d" | tr / -)" & done
wait
failed=""
for d in $layers; do
  log="$tmp/$(echo "$d" | tr / -)"
  if [ -e "$log.ok" ]; then echo "ok: v2/$d"; else cat "$log"; failed="$failed v2/$d"; fi
done
[ -z "$failed" ] || { echo "FAIL:$failed" >&2; exit 1; }

echo "== negative test: a provider that is not in the lock file must be refused =="
rm "$tmp/v2/envs/nonprod/network/.terraform.lock.hcl"
if terraform -chdir="$tmp/v2/envs/nonprod/network" init -backend=false -input=false -lockfile=readonly -no-color >"$tmp/neg" 2>&1 \
  || ! grep -q 'lock' "$tmp/neg"; then
  cat "$tmp/neg"; echo "FAIL: init accepted a provider without a lock entry" >&2; exit 1
fi
echo "ok: rejected"
