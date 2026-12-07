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

variable "enable_guardduty" {
  description = "Enable GuardDuty detector"
  type        = bool
  default     = true
}

variable "enable_security_hub" {
  description = "Enable Security Hub"
  type        = bool
  default     = true
}

variable "guardduty_features" {
  description = "GuardDuty feature toggles"
  type = object({
    s3_protection           = optional(bool, true)
    eks_audit_logs          = optional(bool, true)
    eks_runtime_monitoring  = optional(bool, true)
    malware_protection      = optional(bool, true)
    rds_login_events        = optional(bool, false)
    lambda_network_activity = optional(bool, false)
  })
  default = {}
}

variable "member_accounts" {
  description = "Map of member accounts to enroll in GuardDuty and Security Hub"
  type = map(object({
    account_id = string
    email      = string
  }))
  default = {}
}

variable "securityhub_standards" {
  description = "List of Security Hub standards ARNs to enable"
  type        = list(string)
  default = [
    "arn:aws:securityhub:::ruleset/cis-aws-foundations-benchmark/v/3.0.0",
    "arn:aws:securityhub:::standards/aws-foundational-security-best-practices/v/1.0.0",
  ]
}

variable "enable_cross_region_aggregation" {
  description = "Enable Security Hub cross-region finding aggregation"
  type        = bool
  default     = false
}

variable "alert_email_endpoints" {
  description = "Email addresses for security alert notifications"
  type        = list(string)
  default     = []
}

variable "paging_endpoint_parameter" {
  description = "Name of an SSM String parameter in this account holding the paging service's HTTPS integration URL. Set, the security alerts topic, which carries GuardDuty findings of severity 7 or more and critical Security Hub findings, subscribes it over HTTPS. The URL stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. Empty pages no one."
  type        = string
  default     = ""

  validation {
    condition     = var.paging_endpoint_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.paging_endpoint_parameter))
    error_message = "paging_endpoint_parameter must be an SSM parameter name: a path starting with /."
  }
}

variable "alert_email_parameter" {
  description = "Name of an SSM String parameter in this account holding the alert email address. Set, the security alerts topic subscribes it, beside any literal addresses. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. AWS emails a confirmation link that the address must follow before it receives anything. Empty adds no recipient."
  type        = string
  default     = ""

  validation {
    condition     = var.alert_email_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.alert_email_parameter))
    error_message = "alert_email_parameter must be an SSM parameter name: a path starting with /."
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
