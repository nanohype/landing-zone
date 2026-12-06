variable "environment" {
  description = "Environment name (development, staging, production). A segment of the staging bucket name, the import role name and the SSM discovery prefix, so two environments sharing one account do not collide."
  type        = string

  # Format contract, not a closed enum — same rationale as the other components.
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase, start with a letter, and contain only letters, digits, and hyphens."
  }

  # The tightest name is the staging bucket,
  # <env>-<account:12>-<region>-model-import, which S3 caps at 63.
  validation {
    condition     = length("${var.environment}-000000000000-${var.region}-model-import") <= 63
    error_message = "environment is too long: '<env>-<account:12>-<region>-model-import' must fit S3's 63-char limit. With region='${var.region}', environment has at most ${63 - length(var.region) - 27} chars."
  }
}

variable "region" {
  description = "AWS region. The staging bucket and the import service role are region-scoped — S3's namespace is global and IAM's is account-global — so the region is part of every derived name. The imported model itself is stored and managed by Bedrock, not by this component."
  type        = string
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

variable "staging_noncurrent_expiration_days" {
  description = "Delete non-current versions of staged weight objects after N days. Staged Hugging Face weight files are large and re-uploadable, so superseded versions are expired promptly."
  type        = number
  default     = 7
}

variable "force_destroy_buckets" {
  description = <<-EOT
    Allow the staging bucket to be destroyed while it still holds objects, in any environment.
    Development already allows it unconditionally; this is the opt-in for everywhere else.

    Low stakes here relative to the other components that carry this flag: the bucket holds
    staged Hugging Face weight files, which are re-uploadable from the upstream model, and the
    imported model itself is stored by Bedrock and unaffected by anything this component does.
    The cost of a wrong answer is re-staging, not data loss.
  EOT
  type        = bool
  default     = false
}

variable "permissions_boundary_arn" {
  description = "Permissions-boundary ARN attached to every IAM role this component creates: the import role Bedrock assumes. Empty (default) = no boundary."
  type        = string
  default     = ""

  # IAM refuses a boundary that is not a policy ARN only when the role is
  # created, after a plan that showed nothing wrong.
  validation {
    condition     = var.permissions_boundary_arn == "" || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/.+$", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be empty or an IAM policy ARN: arn:<partition>:iam::<account-id>:policy/<path><name>."
  }
}
