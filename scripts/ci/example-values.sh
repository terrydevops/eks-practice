#!/bin/sh
# example-values.sh <dir>: replace the __PLACEHOLDERS__ (see local.env.example) in a
# temporary copy of the repo with valid example values, so that schemas and
# `terraform validate` can check a plain CI checkout. A checkout that already has
# the real values has no placeholders left and is unchanged.
set -eu
[ -d "${1:-}" ] || { echo "usage: example-values.sh <dir>" >&2; exit 2; }
find "$1" -type f -not -path '*/.terraform/*' \( -name '*.tf' -o -name '*.yaml' \) -exec sed -i \
  -e 's#__GIT_REPO_URL__#https://git.example.com/example/eks-practice.git#g' \
  -e 's#__GITLAB_PROJECT__#example/eks-practice#g' \
  -e 's#__GITLAB_OWNER__#example#g' \
  -e 's#__DNS_ROLE_ARN__#arn:aws:iam::123456789012:role/example-dns#g' \
  -e 's#__TF_STATE_BUCKET__#example-tfstate#g' \
  -e 's#__BASE_DOMAIN__#example.com#g' \
  -e 's#__ADMIN_CIDR__#203.0.113.10/32#g' {} +
# Judge by the output, not the exit code: a grep that fails must not look like
# "nothing left" (BusyBox grep has no --include).
left=$(find "$1" -type f -not -path '*/.terraform/*' \( -name '*.tf' -o -name '*.yaml' \) -exec grep -nE '__[A-Z][A-Z_]+__' /dev/null {} + || true)
if [ -n "$left" ]; then
  echo "$left"; echo "FAIL: placeholder without an example value (add it above)" >&2; exit 1
fi
