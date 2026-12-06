variable "environment" {
  description = "Environment name (development, staging, production)"
  type        = string

  # Format contract, not a closed enum: the platform legitimately uses development, staging,
  # production, prod, hub, org, management, and per-workload derivations, so pinning a
  # fixed set would reject valid environments. This still catches empty/uppercase/typo'd
  # values before they flow into resource names, tags, and SSM paths.
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase, start with a letter, and contain only letters, digits, and hyphens."
  }

  # The worker's permissions boundary is <env>-portal-hub-boundary, which IAM caps
  # at 128 for a policy name.
  validation {
    condition     = length("${var.environment}-portal-hub-boundary") <= 128
    error_message = "environment is too long: the boundary policy '<env>-portal-hub-boundary' must fit IAM's 128-char policy-name limit, so environment has at most 108 chars."
  }
}

variable "oidc_provider_arn" {
  description = "ARN of the hub EKS cluster's IAM OIDC provider"
  type        = string
}

variable "oidc_issuer" {
  description = "The hub EKS cluster's OIDC issuer URL (with or without https://; the scheme is stripped)"
  type        = string
}

variable "namespace" {
  description = "Kubernetes namespace the portal worker ServiceAccount lives in"
  type        = string
  default     = "portal"
}

variable "service_account_name" {
  description = "The portal worker ServiceAccount name (the chart names it `<release>-worker`)"
  type        = string
  default     = "portal-worker"
}

variable "role_name" {
  description = "Name of the portal hub worker IRSA role"
  type        = string
  default     = "portal-worker"


  validation {
    condition     = length(var.role_name) >= 1 && length(var.role_name) <= 64
    error_message = "role_name must be 1 to 64 characters, IAM's role-name limit."
  }
}

variable "state_bucket_name" {
  description = "S3 bucket holding portal's OpenTofu state (the chart's objectStore.bucket)"
  type        = string

  # The access-log bucket beside it is <state_bucket_name>-logs, which S3 caps at 63.
  validation {
    condition     = length(var.state_bucket_name) >= 3 && length("${var.state_bucket_name}-logs") <= 63
    error_message = "state_bucket_name must be 3+ chars and leave room for the '-logs' access-log sibling within S3's 63-char limit."
  }
}

variable "team" {
  description = "Owning team tag"
  type        = string
  default     = "platform"
}

variable "tags" {
  description = "Common resource tags"
  type        = map(string)
  default     = {}
}
