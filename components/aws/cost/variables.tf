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

# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here.
# tflint-ignore: terraform_unused_declarations
variable "region" {
  description = "AWS region"
  type        = string
}

variable "monthly_budget_limit" {
  description = "Monthly budget limit in USD"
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
  description = "Email addresses for budget notifications"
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
  description = "Enable AWS Cost Anomaly Detection"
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

variable "team" {
  description = "Owning team for this component"
  type        = string
}

variable "enable_tenant_anomaly_detection" {
  description = "Watch each tenant's spend for anomalies: one Cost Anomaly Detection monitor per PlatformId in tenant_platform_ids, alerting the cost-alerts topic as soon as a tenant's anomaly reaches tenant_anomaly_threshold. PlatformId must be an active cost allocation tag, or the monitors see no spend: a payer activates it, in an organization through cost_allocation_tag_keys in the management repository's org-cost leaf, and in an account that belongs to no organization in its own Billing and Cost Management console (docs/operations.md, Budget Alerts)."
  type        = bool
  default     = false

  validation {
    condition     = !var.enable_tenant_anomaly_detection || length(var.tenant_platform_ids) > 0
    error_message = "enable_tenant_anomaly_detection watches the tenants tenant_platform_ids names: list at least one."
  }

  validation {
    condition     = !var.enable_tenant_anomaly_detection || length(var.budget_alert_emails) > 0 || var.alert_email_parameter != ""
    error_message = "Tenant anomaly alerts reach the cost-alerts topic, which needs a recipient: name the account's alert email parameter in alert_email_parameter (docs/operations.md, Alert recipients), or list budget_alert_emails."
  }
}

variable "tenant_platform_ids" {
  description = "The PlatformId of each tenant whose spend gets its own anomaly monitor: <cluster_name>-<platform>, the value tenant-substrate tags every one of that tenant's datastores with, and the operator's budgets query. Kept by hand, so it drifts from the Platform CRs: change it with the environment's tenants.selection.yaml. Read only while enable_tenant_anomaly_detection is on."
  type        = set(string)
  default     = []

  validation {
    condition     = alltrue([for id in var.tenant_platform_ids : can(regex("^[a-z0-9][a-z0-9-]*[a-z0-9]$", id))])
    error_message = "Each of tenant_platform_ids must be a PlatformId, <cluster_name>-<platform>: lower-case letters, digits and hyphens."
  }
}

variable "tenant_anomaly_threshold" {
  description = "Dollar threshold for tenant anomaly alerts"
  type        = number
  default     = 100
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}
