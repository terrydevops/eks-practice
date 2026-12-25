variable "environment" {
  description = "Environment name (dev/staging/prod) — also a cluster Secret label."
  type        = string
}

variable "gitops_metadata" {
  description = "Metadata map from the cluster layer, written as ArgoCD cluster Secret annotations."
  type        = map(string)
}

variable "gitops_repo_url" {
  description = "Git repo ArgoCD deploys from. Written to the cluster Secret annotations, the AppProjects and the root app."
  type        = string

  validation {
    condition     = can(regex("^https://[^/@]+/.+[.]git$", var.gitops_repo_url))
    error_message = "Use https://<host>/<path>.git, without credentials in the URL."
  }
}

variable "addons" {
  description = "Addon enable flags consumed by the addons ApplicationSet (e.g. enable_karpenter=true)."
  type        = map(string)
  default     = {}
}
