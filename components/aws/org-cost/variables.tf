variable "environment" {
  description = "Environment name"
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

# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here.
# tflint-ignore: terraform_unused_declarations
variable "region" {
  description = "AWS region"
  type        = string
}

variable "org_budget_limit" {
  description = "Organization-wide monthly budget limit in USD"
  type        = number
}

variable "budget_alert_thresholds" {
  description = "Percentage thresholds for budget alerts"
  type        = list(number)
  default     = [50, 80, 100, 120]

  validation {
    condition     = length(var.budget_alert_thresholds) == 0 || length(var.budget_alert_emails) > 0 || var.alert_email_parameter != ""
    error_message = "A budget alert threshold needs a recipient: name the account's alert email parameter in alert_email_parameter (docs/operations.md, Alert recipients), or list budget_alert_emails. AWS Budgets refuses a notification without a subscriber, and only at apply."
  }
}

variable "budget_alert_emails" {
  description = "Email addresses for budget and anomaly notifications"
  type        = list(string)
  default     = []
}

variable "alert_email_parameter" {
  description = "Name of an SSM String parameter in this account holding the email address budget and cost-anomaly alerts reach, beside any budget_alert_emails. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. AWS Budgets and Cost Anomaly Detection email it directly. Empty adds no recipient."
  type        = string
  default     = ""

  validation {
    condition     = var.alert_email_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.alert_email_parameter))
    error_message = "alert_email_parameter must be an SSM parameter name: a path starting with /."
  }
}

variable "enable_anomaly_detection" {
  description = "Enable AWS Cost Anomaly Detection monitors"
  type        = bool
  default     = true

  validation {
    condition     = !var.enable_anomaly_detection || length(var.budget_alert_emails) > 0 || var.alert_email_parameter != ""
    error_message = "Anomaly detection needs a recipient: name the account's alert email parameter in alert_email_parameter (docs/operations.md, Alert recipients), or list budget_alert_emails. An anomaly subscription without a subscriber does not plan."
  }
}

variable "anomaly_threshold" {
  description = "Dollar threshold for anomaly alerts"
  type        = number
  default     = 100
}

variable "enable_compute_optimizer" {
  description = "Enable AWS Compute Optimizer org-wide enrollment"
  type        = bool
  default     = true
}

variable "enable_cur_export" {
  description = "Enable CUR 2.0 data export"
  type        = bool
  default     = false
}

variable "cost_categories" {
  description = "Map of cost categories to create"
  type = map(object({
    rule_version  = optional(string, "CostCategoryExpression.v1")
    default_value = optional(string, "Other")
    rules = list(object({
      value = string
      rule = object({
        tags = object({
          key    = string
          values = list(string)
        })
      })
    }))
  }))
  default = {}

  # Cost Explorer accepts exactly one rule version, CostCategoryExpression.v1, and rejects
  # any other value at CreateCostCategoryDefinition. Rejecting it here fails the plan, not
  # the apply.
  validation {
    condition     = alltrue([for c in values(var.cost_categories) : c.rule_version == "CostCategoryExpression.v1"])
    error_message = "cost_categories[*].rule_version must be \"CostCategoryExpression.v1\", the only rule version Cost Explorer accepts."
  }
}

variable "cost_allocation_tag_keys" {
  description = "User-defined tag keys to activate as cost allocation tags, so Cost Explorer, the CUR and budget tag filters can use them. Environment comes first: every cost budget filters on it and sees $0 until it is active. PlatformId, which tenant-substrate stamps on each tenant datastore, comes next. AWS lists a key only once a resource carrying it has billed, up to 24 hours after, and an apply naming a key it does not list yet fails. Add a key after it has billed. Empty, the default, activates none."
  type        = list(string)
  default     = []

  # The provider refuses an empty key or one over 1,024 characters only at apply.
  validation {
    condition     = alltrue([for k in var.cost_allocation_tag_keys : length(k) >= 1 && length(k) <= 1024])
    error_message = "every cost_allocation_tag_keys entry must be 1 to 1024 characters."
  }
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
    Value of the BackupPolicy tag stamped on this component's record buckets,
    matching an aws_backup_selection key in the backup component so the central
    plan's tag selector picks them up.

    Empty (the default) stamps nothing. Opt-in rather than fail-safe because
    enrolling a resource in a plan is a billed act, and a component that enrolled
    every bucket it created would put backup cost in an account whose operator
    never asked for it.

    Worth a deliberate decision here rather than elsewhere: these buckets hold the
    org's audit record, and S3 versioning protects an object from being
    overwritten, not the bucket from being emptied by someone who can empty it.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.backup_policy == "" || can(regex("^[a-z][a-z0-9-]*$", var.backup_policy))
    error_message = "backup_policy must be empty, or a lowercase plan key (letters, digits, hyphens) matching a key in the backup component's backup_plans."
  }
}
