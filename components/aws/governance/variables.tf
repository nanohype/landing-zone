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
}

variable "region" {
  description = "AWS region"
  type        = string
}

# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here.
# tflint-ignore: terraform_unused_declarations
variable "cluster_sg_id" {
  description = "EKS cluster security group ID"
  type        = string
}

variable "cluster_name" {
  description = "Name of the EKS cluster the Pod Identity association targets."
  type        = string
}

variable "tenants" {
  description = "Map of governance tenant configurations"
  type = map(object({
    deletion_protection    = optional(bool, true)
    event_bridge_enabled   = optional(bool, true)
    point_in_time_recovery = optional(bool, true)
    lifecycle_ia_days      = optional(number, 90)
    lifecycle_glacier_days = optional(number, 365)
    archive_retention_days = optional(number, 90)
  }))

  # no-doubled-env: reject a tenant key that repeats the environment token, which
  # would compose into a doubled "<env>-governance-<env>-…" name.
  validation {
    condition     = alltrue([for k in keys(var.tenants) : k != var.environment && !startswith(k, "${var.environment}-")])
    error_message = "a tenant key must not equal or be prefixed with the environment token '${var.environment}-': it composes into a doubled '<env>-governance-<env>…' resource name."
  }

  # bucket-global-uniqueness budget: governance is the tightest tenant namespace —
  # <env>-governance-<tenant>-<account:12>-guardrails against S3's 63-char limit.
  validation {
    condition     = alltrue([for k in keys(var.tenants) : length("${var.environment}-governance-${k}-000000000000-guardrails") <= 63])
    error_message = "a tenant key is too long: '<env>-governance-<tenant>-<account:12>-guardrails' must fit S3's 63-char limit. With environment='${var.environment}' and a 12-char account id, a tenant key has at most ${63 - length(var.environment) - 36} chars."
  }
}

variable "force_destroy_buckets" {
  description = <<-EOT
    Permit a full teardown of this component in any environment: empty its S3 audit and
    guardrail buckets, and clear deletion protection on its audit and cost tables. Development
    already permits both unconditionally; this is the opt-in for everywhere else.

    One lever, every gate. A teardown gate that stays armed while its siblings open does not
    protect the data — it empties the buckets and then wedges on the tables.

    It exists because a cluster here is an agent-managed, often short-lived thing — eks-fleet
    vends spokes with a ttlDays and a hub reaper that deletes them on expiry — so a teardown is
    an ordinary lifecycle event rather than an emergency. Without this, a reverse teardown of a
    non-development spoke wedges on BucketNotEmpty (both buckets are versioned) and leaves the
    cluster, VPC and NAT gateways standing and billing.

    Deliberately two acts, not one flag: neither takes effect until a successful apply lands
    them in state, so an operator (or an agent) must apply with this set and only then destroy.
    There is no single command that reaches a populated production audit bucket.

    What it exposes: the tenant's audit archive and guardrail artifacts, and the audit and cost
    tables (which keep point-in-time recovery — that is a separate control and this flag does
    not touch it). Leave it false unless the cluster is genuinely disposable.
  EOT
  type        = bool
  default     = false
}

variable "team" {
  description = "Owning team for this component"
  type        = string
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}

variable "backup_policy" {
  description = <<-EOT
    Value of the BackupPolicy tag stamped on this component's data stores, matching
    an aws_backup_selection key in the backup component so the central plan's tag
    selector picks them up.

    Empty (the default) stamps nothing and the stores are backed up by nothing.
    That is opt-in rather than fail-safe on purpose: enrolling a resource in a plan
    is a billed act, and a component that silently enrolled every store it created
    would put backup cost in an account whose operator never asked for it. What the
    default must not do is hide the choice — the tag's absence is visible in the
    plan, and scripts/check-backup-coverage.py fails on any data store where the
    tag can neither be set nor is exempt with a reason.
  EOT
  type        = string
  default     = ""

  # A value that matches no plan key selects nothing, so it reads as protected
  # while being ignored. This root cannot see the backup component's keys, so it
  # asserts the shape only.
  validation {
    condition     = var.backup_policy == "" || can(regex("^[a-z][a-z0-9-]*$", var.backup_policy))
    error_message = "backup_policy must be empty, or a lowercase plan key (letters, digits, hyphens) matching a key in the backup component's backup_plans."
  }
}

variable "permissions_boundary_arn" {
  description = "Permissions-boundary ARN attached to every IAM role this component creates: each tenant's workload identities (audit-writer and governance-api). Empty (default) = no boundary."
  type        = string
  default     = ""

  # IAM refuses a boundary that is not a policy ARN only when the role is
  # created, after a plan that showed nothing wrong.
  validation {
    condition     = var.permissions_boundary_arn == "" || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/.+$", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be empty or an IAM policy ARN: arn:<partition>:iam::<account-id>:policy/<path><name>."
  }
}
