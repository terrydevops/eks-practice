variable "cluster_name" {
  description = "EKS cluster name."
  type        = string
}

variable "cluster_version" {
  description = "Kubernetes minor version."
  type        = string
  default     = "1.34"
}

variable "node_version" {
  description = "Kubernetes minor version of the managed node group. Null = cluster_version."
  type        = string
  default     = null
}

variable "node_ami_release_version" {
  description = "Bottlerocket release of the managed node group (<version>-<commit>). Null = the latest when the group is created."
  type        = string
  default     = null
}

variable "addon_versions" {
  description = "EKS addon name -> version. An addon that is not listed gets the EKS default for the cluster version (aws-ebs-csi-driver: only at creation)."
  type        = map(string)
  default     = {}

  validation {
    condition = length(setsubtract(keys(var.addon_versions),
    ["coredns", "kube-proxy", "vpc-cni", "eks-pod-identity-agent", "aws-ebs-csi-driver"])) == 0
    error_message = "Unknown addon name in addon_versions: it would be ignored."
  }
}

variable "api_public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint."
  type        = list(string)

  validation {
    condition     = length(var.api_public_access_cidrs) > 0 && !contains(var.api_public_access_cidrs, "0.0.0.0/0")
    error_message = "List the admin CIDRs; the API endpoint must not be open to the internet."
  }
}

variable "vpc_id" {
  description = "VPC ID (from the network layer)."
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs for the control plane and nodes."
  type        = list(string)
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}

variable "dns_role_arn" {
  description = "Cross-account Route53 role external-dns assumes (mgmt account)."
  type        = string
  default     = "__DNS_ROLE_ARN__"
}
