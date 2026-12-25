###
# GitOps bootstrap — the ONLY layer that touches the cluster (helm/kubernetes
# providers), so this layer's plan/apply is gated to protected branches.
#
# It does four things via the GitOps Bridge module:
#   1. install ArgoCD (helm)
#   2. write the cluster's metadata (from the cluster layer) onto the ArgoCD
#      cluster Secret as annotations  ← the "bridge"
#   3. create the AppProjects. They are here, not in gitops/, because sourceRepos
#      needs the repo URL and an AppProject cannot read the annotations.
#   4. create the root app-of-apps Application pointing at gitops/ in this repo
#
# The repo URL is not in git: var.gitops_repo_url feeds 2, 3 and 4.
#
# After this, ALL addons + apps are managed by ArgoCD from git. Terraform never
# installs another Helm chart.
###
module "gitops_bridge_bootstrap" {
  source  = "gitops-bridge-dev/gitops-bridge/helm"
  version = "~> 0.1"

  cluster = {
    cluster_name = var.gitops_metadata.aws_cluster_name
    environment  = var.environment
    # -> ArgoCD cluster Secret annotations
    metadata = merge(var.gitops_metadata, { gitops_repo_url = var.gitops_repo_url })
    addons   = var.addons # enable flags consumed by the ApplicationSet
  }

  apps = {
    for name in ["platform", "apps"] : "project-${name}" => templatefile(
      "${path.module}/projects/${name}.yaml", { gitops_repo_url = var.gitops_repo_url }
    )
  }

  install = true # install ArgoCD via helm
}

# Root app-of-apps: ArgoCD then renders addons + apps from these git paths. A second
# call of the same module (no install, no cluster Secret), so that the AppProjects
# exist before anything that uses them.
module "gitops_bridge_root_app" {
  source  = "gitops-bridge-dev/gitops-bridge/helm"
  version = "~> 0.1"

  install = false
  cluster = null
  apps = {
    bootstrap = templatefile("${path.module}/bootstrap-app.yaml", { gitops_repo_url = var.gitops_repo_url })
  }

  depends_on = [module.gitops_bridge_bootstrap]
}
