#!/usr/bin/env bash
# GitOps manifests: render, validate against the schemas, apply our own Kyverno
# policies. ArgoCD deploys v2/gitops/** as soon as it is merged, so this is the
# only check between a merge and the cluster.
#
# Not covered: rendering the upstream Helm charts with our values, and the schemas
# of the Chaos Mesh kinds listed in SKIP_KINDS (not in the CRD catalog).
# Runs inside the alpine/k8s image -- locally via scripts/security.sh.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
fail() { echo "FAIL: $*" >&2; exit 1; }
echo "== no placeholders in what ArgoCD reads =="
# ArgoCD reads git directly, without the localvals filter: a placeholder would be
# deployed as is. Such values belong in the GitOps Bridge annotations instead
# (envs/nonprod/gitops). flux/ is not deployed by ArgoCD.
no_placeholders() {
  local left
  left=$(find "$1" -type f -not -name '*.md' -not -path '*/flux/*' -exec grep -nE '__[A-Z][A-Z_]+__' /dev/null {} + || true)
  [ -z "$left" ] || { echo "$left"; return 1; }
}
no_placeholders v2/gitops || fail "placeholder in a manifest that ArgoCD deploys"
mkdir "$tmp/ph"; echo "host: __BASE_DOMAIN__" >"$tmp/ph/a.yaml"
if no_placeholders "$tmp/ph" >/dev/null; then fail "the placeholder check does not work"; fi
echo "ok (and the negative test was rejected)"

# Work on a copy with the placeholders filled in.
cp -R v2 tests "$tmp/"
sh scripts/ci/example-values.sh "$tmp/v2"
cd "$tmp"

K8S_VERSION=1.34.0 # keep in step with cluster_version
# Schemas are fetched at a fixed commit.
K8S_SCHEMAS=https://raw.githubusercontent.com/yannh/kubernetes-json-schema/d1c4696e4196b30341bd6831f1eaead0585ce936
CRD_SCHEMAS=https://raw.githubusercontent.com/datreeio/CRDs-catalog/6e41066928e40c53fca051e347546547ec96bb43
SKIP_KINDS=PodChaos,NetworkChaos,StressChaos,chaos-mesh.org/v1alpha1/Schedule
# Same version as the cluster: chart kyverno 3.8.1 -> app v1.18.1.
KYVERNO_VERSION=v1.18.1
case "$(uname -m)" in
  x86_64) arch=x86_64 sha=5e6bba9ca85beec6c93e94ca7fb0972a66df3b2e67636a08bef090cd3fc6535c ;;
  aarch64) arch=arm64 sha=55eb60200925bf878b020e8af8771ce800d85d2186724a93155058c103ce6bf9 ;;
  *) fail "no pinned Kyverno CLI for $(uname -m)" ;;
esac

conform() {
  kubeconform -strict -summary -skip "$SKIP_KINDS" -kubernetes-version "$K8S_VERSION" \
    -schema-location "$K8S_SCHEMAS/{{ .NormalizedKubernetesVersion }}-standalone{{ .StrictSuffix }}/{{ .ResourceKind }}{{ .KindSuffix }}.json" \
    -schema-location "$CRD_SCHEMAS/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json" "$@"
}

echo "== render =="
mkdir "$tmp/out" "$tmp/apps"
for d in v2/gitops/apps/*/overlays/*/; do
  name=$(echo "$d" | cut -d/ -f4,6 | tr / -)
  kustomize build "$d" >"$tmp/apps/$name.yaml"; echo "$d"
done
for d in v2/gitops/flux/apps/*/; do
  kustomize build "$d" >"$tmp/out/flux-$(basename "$d").yaml"; echo "$d"
done
for d in v2/gitops/charts/*/; do
  helm lint --quiet "$d"
  helm template "$(basename "$d")" "$d" >"$tmp/out/chart-$(basename "$d").yaml"; echo "$d"
done

echo "== schemas (kubernetes $K8S_VERSION + CRDs) =="
find v2/gitops -name '*.yaml' -not -path 'v2/gitops/charts/*' -not -path 'v2/gitops/apps/*' \
  -not -path 'v2/gitops/flux/apps/*' >"$tmp/static"
# AppProjects + root app, created by Terraform (templatefile).
find v2/modules/gitops-bootstrap -name '*.yaml' >>"$tmp/static"
[ -s "$tmp/static" ] || fail "no manifests found"
mapfile -t static <"$tmp/static"
conform "${static[@]}" "$tmp"/out/*.yaml "$tmp"/apps/*.yaml

echo "== kyverno policies on the apps =="
curl -sSfL --retry 3 -o "$tmp/kyverno.tgz" \
  "https://github.com/kyverno/kyverno/releases/download/$KYVERNO_VERSION/kyverno-cli_${KYVERNO_VERSION}_linux_$arch.tar.gz"
echo "$sha  $tmp/kyverno.tgz" | sha256sum -c - >/dev/null || fail "Kyverno CLI checksum mismatch"
tar -xzf "$tmp/kyverno.tgz" -C "$tmp" kyverno
for f in "$tmp"/apps/*.yaml; do
  "$tmp/kyverno" apply v2/gitops/addons/kyverno-policies --resource "$f" >"$tmp/log" 2>&1 \
    || { cat "$tmp/log"; fail "$(basename "$f") violates a policy"; }
  # No rule matched = nothing was checked (e.g. a namespace outside *-app).
  grep -Eq 'pass: [1-9]' "$tmp/log" || { cat "$tmp/log"; fail "no policy matched $(basename "$f")"; }
  echo "$(basename "$f"): $(grep 'pass:' "$tmp/log")"
done

echo "== negative tests: each fixture must be rejected =="
for f in tests/security/schema/*.yaml tests/security/policy/*.yaml; do
  want=$(sed -n 's/^# expect: //p' "$f")
  if [[ $f == */schema/* ]]; then conform "$f" >"$tmp/neg" 2>&1 && rc=0 || rc=$?
  else "$tmp/kyverno" apply v2/gitops/addons/kyverno-policies --resource "$f" >"$tmp/neg" 2>&1 && rc=0 || rc=$?; fi
  if [ "$rc" = 0 ] || [ -z "$want" ] || ! grep -qF -- "$want" "$tmp/neg"; then
    cat "$tmp/neg"; fail "$f was not rejected with '$want'"
  fi
  echo "ok: $f rejected ($want)"
done
