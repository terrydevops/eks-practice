#!/usr/bin/env bash
###
# One-shot teardown of eks-practice-nonprod.
#
# `terraform destroy` alone LEAKS the resources that GitOps controllers create
# outside TF state -- ALBs (from Ingress), their security groups, EBS volumes
# (from PVC), Karpenter EC2 nodes -- and then the ACM cert (in use by the ALBs)
# and the VPC destroy both fail. So this script:
#   1. stops the ArgoCD controllers and every workload that mounts a PVC, then
#      deletes Ingresses/PVCs/NodePools via kubectl (if the cluster is reachable)
#      and stops if any EBS volume of the cluster is left,
#   2. FORCE-deletes any load balancer the controller didn't remove (also catches
#      orphans left by a previous failed run),
#   3. destroys gitops + cluster layers,
#   4. deletes the orphaned ALB security groups (only possible once the node SG
#      that references them is gone with the cluster),
#   5. destroys the network layer.
#
# Safety: kubectl uses a throwaway kubeconfig for $CLUSTER (never your current
# context); load balancers / security groups are matched by the controller's
# cluster tag, not by name; a failed AWS query stops the run instead of being
# read as "nothing left".
#
# Bootstrap (state bucket + DNS role), the CI layer, and the SSM parameters are
# KEPT, so `apply-all.sh` can rebuild in one shot. Orphaned Route53 records
# (external-dns is upsert-only) are left behind -- they cost nothing and get
# re-upserted on rebuild.
#
# Usage:  AWS_PROFILE=k8s-sub ./destroy-all.sh
###
set -euo pipefail
export AWS_PROFILE=${AWS_PROFILE:-k8s-sub}
REGION=${REGION:-ap-southeast-2}
cd "$(dirname "$0")"                     # v2/
ENVDIR=envs/nonprod
CLUSTER=eks-practice-nonprod
CLUSTER_TAG=elbv2.k8s.aws/cluster        # set by the AWS Load Balancer Controller

die() { echo "ERROR: $*" >&2; exit 1; }

# ARNs of load balancers tagged as belonging to $CLUSTER. Non-zero on any failure.
cluster_lbs() {
  local arns arn owner
  arns=$(aws elbv2 describe-load-balancers --region "$REGION" \
          --query "LoadBalancers[].LoadBalancerArn" --output text) || return 1
  for arn in $arns; do
    if ! owner=$(aws elbv2 describe-tags --region "$REGION" --resource-arns "$arn" \
          --query "TagDescriptions[0].Tags[?Key=='$CLUSTER_TAG'].Value" --output text 2>&1); then
      case "$owner" in *LoadBalancerNotFound*) continue ;; esac # deleted meanwhile
      echo "$owner" >&2; return 1
    fi
    if [ "$owner" = "$CLUSTER" ]; then echo "$arn"; fi
  done
}

# IDs of security groups the controller created for $CLUSTER.
cluster_sgs() {
  aws ec2 describe-security-groups --region "$REGION" \
    --filters "Name=tag:$CLUSTER_TAG,Values=$CLUSTER" \
    --query "SecurityGroups[].GroupId" --output text
}

# Workloads / running pods that use a PVC (a mounted PVC cannot be deleted).
# shellcheck disable=SC2016  # $pvc and $p are go-template variables, not shell
PVC_OWNERS_TPL='{{range .items}}{{$pvc := false}}{{if .spec.volumeClaimTemplates}}{{$pvc = true}}{{end}}{{range .spec.template.spec.volumes}}{{if .persistentVolumeClaim}}{{$pvc = true}}{{end}}{{end}}{{if $pvc}}{{.metadata.namespace}} {{.kind}}/{{.metadata.name}}{{"\n"}}{{end}}{{end}}'
# shellcheck disable=SC2016
PVC_PODS_TPL='{{range .items}}{{$p := .}}{{range .spec.volumes}}{{if .persistentVolumeClaim}}{{$p.metadata.namespace}}/{{$p.metadata.name}}{{"\n"}}{{end}}{{end}}{{end}}'

stop_pvc_workloads() {
  local crd crds owners ns obj pods try
  # The Prometheus Operator reverts a manual scale-down, so delete its CRs; their
  # StatefulSets are then garbage-collected.
  crds=$(kubectl get crd prometheuses.monitoring.coreos.com alertmanagers.monitoring.coreos.com \
          --ignore-not-found -o name) || die "cannot list the Prometheus Operator CRDs"
  for crd in $crds; do
    kubectl delete "${crd#*/}" --all -A --timeout=120s || die "cannot delete ${crd#*/}"
  done
  for try in $(seq 1 24); do
    pods=$(kubectl get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed \
            -o go-template="$PVC_PODS_TPL") || die "cannot list the pods that use a PVC"
    [ -z "$pods" ] && { echo "   stopped."; return 0; }
    [ "$try" = 24 ] && die "pods still using a PVC: $pods"
    owners=$(kubectl get deployments,statefulsets -A -o go-template="$PVC_OWNERS_TPL") \
      || die "cannot list the workloads that use a PVC"
    while read -r ns obj; do
      [ -n "$obj" ] || continue
      kubectl -n "$ns" scale "$obj" --replicas=0 </dev/null || true # retried; may be gone already
    done <<<"$owners"
    sleep 5
  done
}

# EBS volumes of $CLUSTER that still exist: those recorded from its PVs ($PV_VOLS)
# plus those the EBS CSI driver tagged with the cluster name.
PV_VOLS=""
cluster_volumes() {
  local tagged known=""
  tagged=$(aws ec2 describe-volumes --region "$REGION" \
    --filters "Name=tag:ebs.csi.aws.com/cluster,Values=true" "Name=tag-key,Values=kubernetes.io/cluster/$CLUSTER" \
    --query "Volumes[].VolumeId" --output text) || return 1
  if [ -n "$PV_VOLS" ]; then
    # a filter (unlike --volume-ids) does not fail on volumes that are gone
    known=$(aws ec2 describe-volumes --region "$REGION" \
      --filters "Name=volume-id,Values=${PV_VOLS// /,}" \
      --query "Volumes[].VolumeId" --output text) || return 1
  fi
  printf '%s\n%s\n' "$tagged" "$known" | tr -s ' \t' '\n' | sed '/^$/d' | sort -u
}

# require_no_volumes <tries>: poll every 5s, stop the script if any volume is left.
require_no_volumes() {
  local vols try
  for try in $(seq 1 "$1"); do
    vols=$(cluster_volumes) || die "cannot list EBS volumes; stopping before terraform destroy"
    [ -z "$vols" ] && { echo "   no EBS volumes left."; return 0; }
    [ "$try" = "$1" ] || sleep 5
  done
  die "EBS volumes of $CLUSTER still exist: $(echo "$vols" | tr '\n' ' ')
Check their contents, delete them (aws ec2 delete-volume --region $REGION --volume-id <id>), then re-run."
}

ACCOUNT=$(aws sts get-caller-identity --query Account --output text) \
  || die "cannot authenticate to AWS with profile $AWS_PROFILE"

echo "Target: cluster $CLUSTER, account $ACCOUNT, region $REGION"
echo "This DESTROYS $CLUSTER: gitops + cluster + network layers,"
echo "and cleans the controller-managed ALBs / security groups / EBS / nodes."
echo "KEPT: bootstrap (state bucket + DNS role), the ci layer, and SSM parameters."
read -rp "Type 'destroy' to continue: " ans
[ "$ans" = "destroy" ] || { echo "aborted."; exit 1; }

# 1) In-cluster cleanup (only if the cluster is still reachable). The private
#    kubeconfig guarantees every kubectl call below hits $CLUSTER.
KUBECONFIG=$(mktemp "${TMPDIR:-/tmp}/eks-practice-kubeconfig.XXXXXX")
export KUBECONFIG
trap 'rm -f "$KUBECONFIG"' EXIT
cluster_exists=yes
if ! err=$(aws eks describe-cluster --region "$REGION" --name "$CLUSTER" 2>&1 >/dev/null); then
  case "$err" in
    *ResourceNotFoundException*) cluster_exists=no ;;
    *) die "cannot look up cluster $CLUSTER: $err" ;;
  esac
fi
if [ "$cluster_exists" = yes ]; then
  aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null \
    || die "cannot create a kubeconfig for $CLUSTER"
fi

# The API endpoint only accepts ADMIN_CIDR. Never read "blocked" as "gone": skipping
# the in-cluster cleanup would leak the Karpenter nodes.
if [ "$cluster_exists" = yes ] && ! err=$(kubectl cluster-info 2>&1); then
  die "cluster $CLUSTER exists but its API is not reachable: $err
If your public IP changed: update ADMIN_CIDR in local.env, commit or stash your work
and run scripts/setup-local.sh (it checks the files out again),
terraform apply envs/nonprod/cluster, then re-run."
fi

if [ "$cluster_exists" = yes ]; then
  # Stop the controllers instead of patching each Application: the ApplicationSet
  # controller would restore syncPolicy.automated and selfHeal would then recreate
  # the Ingresses (and their ALBs) we are about to delete.
  echo "== stopping the ArgoCD controllers so they don't recreate what we delete =="
  argo_sel='app.kubernetes.io/component in (application-controller,applicationset-controller)'
  ctrls=$(kubectl get deployments,statefulsets -n argocd -l "$argo_sel" -o name) \
    || die "cannot list the ArgoCD controllers"
  for c in $ctrls; do
    kubectl -n argocd scale "$c" --replicas=0 || die "cannot stop $c"
  done
  for try in $(seq 1 24); do
    pods=$(kubectl get pods -n argocd -l "$argo_sel" -o name) || die "cannot list the ArgoCD controller pods"
    [ -z "$pods" ] && { echo "   stopped."; break; }
    [ "$try" = 24 ] && die "ArgoCD controllers still running: $pods"
    sleep 5
  done
  echo "   (to resume GitOps after an aborted run, scale them back to 1 replica)"

  echo "== deleting Ingresses (LB controller deletes the ALBs via finalizer) =="
  kubectl delete ingress --all -A --ignore-not-found --timeout=120s || true

  echo "== stopping the workloads that use a PVC =="
  PV_VOLS=$(kubectl get pv -o jsonpath='{range .items[?(@.spec.csi.driver=="ebs.csi.aws.com")]}{.spec.csi.volumeHandle}{" "}{end}') \
    || die "cannot list the persistent volumes"
  PV_VOLS=${PV_VOLS% }
  stop_pvc_workloads

  # Before the NodePools: the CSI driver must still be running to delete volumes.
  echo "== deleting PVCs (EBS CSI deletes the volumes) =="
  kubectl delete pvc --all -A --ignore-not-found --timeout=120s || die "some PVCs could not be deleted"
  require_no_volumes 36

  echo "== deleting Karpenter NodePools (drains any Karpenter nodes) =="
  kubectl delete nodepools.karpenter.sh --all --ignore-not-found --timeout=120s || true
else
  echo "== cluster $CLUSTER is gone; skipping in-cluster cleanup =="
  echo "== checking for EBS volumes left by $CLUSTER =="
  require_no_volumes 1
fi

# 2) Make sure every load balancer of this cluster is really gone before the
#    cluster destroy (the ACM cert is in use until then). Runs regardless of
#    cluster reachability, so it also cleans orphans of a previous failed run.
echo "== ensuring all load balancers of $CLUSTER are gone =="
for try in $(seq 1 24); do
  arns=$(cluster_lbs) || die "cannot list load balancers; stopping before terraform destroy"
  [ -z "$arns" ] && { echo "   all gone."; break; }
  [ "$try" = 24 ] && die "load balancers still present: $arns"
  for arn in $arns; do
    echo "   still present, force-deleting: $arn"
    aws elbv2 delete-load-balancer --region "$REGION" --load-balancer-arn "$arn" || true # retried
  done
  sleep 10
done

# 3) Destroy gitops + cluster (needs the cluster alive for gitops, then removes
#    EKS + node group + addon IAM + the now-free ACM cert).
for layer in gitops cluster; do
  echo
  echo "==================== terraform destroy: $layer ===================="
  terraform -chdir="$ENVDIR/$layer" init    -input=false
  terraform -chdir="$ENVDIR/$layer" destroy -input=false -auto-approve
done

# 4) Delete the orphaned ALB security groups (LB-controller managed, not in TF).
#    Only deletable now: while the cluster existed, the node SG referenced them.
echo
echo "== deleting orphaned load balancer security groups of $CLUSTER =="
for try in $(seq 1 6); do
  sgs=$(cluster_sgs) || die "cannot list security groups; stopping before the network destroy"
  [ -z "$sgs" ] && { echo "   all gone."; break; }
  [ "$try" = 6 ] && die "security groups still present: $sgs"
  for sg in $sgs; do
    aws ec2 delete-security-group --region "$REGION" --group-id "$sg" || true # retried
  done
  sleep 10
done

# 5) Destroy the network layer (VPC -- now free of ALB SGs/ENIs).
echo
echo "==================== terraform destroy: network ===================="
terraform -chdir="$ENVDIR/network" init    -input=false
terraform -chdir="$ENVDIR/network" destroy -input=false -auto-approve

echo
echo "==================== teardown complete ===================="
echo "Bootstrap + ci + SSM kept. Rebuild any time with:  AWS_PROFILE=$AWS_PROFILE ./apply-all.sh"
