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

  # The spoke role is <env>-portal-spoke, which IAM caps at 64.
  validation {
    condition     = length("${var.environment}-portal-spoke") <= 64
    error_message = "environment is too long: the spoke role '<env>-portal-spoke' must fit IAM's 64-char role-name limit, so environment has at most 51 chars."
  }
}

variable "portal_hub_role_arn" {
  description = "ARN of the portal hub worker role allowed to assume this spoke role (the only trusted principal)"
  type        = string
}

variable "external_id" {
  description = "sts:ExternalId the hub worker must present when assuming the spoke role (confused-deputy guard; not a secret)"
  type        = string
  default     = "portal"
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
