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

  # The break-glass role is <env>-break-glass, which IAM caps at 64.
  validation {
    condition     = length("${var.environment}-break-glass") <= 64
    error_message = "environment is too long: the break-glass role '<env>-break-glass' must fit IAM's 64-char role-name limit, so environment has at most 52 chars."
  }
}

# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here.
# tflint-ignore: terraform_unused_declarations
variable "region" {
  description = "AWS region"
  type        = string
}

variable "team" {
  description = "Owning team for this component"
  type        = string
}

variable "trusted_account_ids" {
  description = <<-EOT
    AWS account IDs allowed to assume the break-glass role. Every entry becomes
    an `arn:<partition>:iam::<id>:root` principal on the role's trust policy,
    MFA-gated.

    No default, and both an empty list and the documented management-account
    placeholder are refused, because either produces the same outcome: an
    AdministratorAccess role that nobody can assume, on the one control whose
    entire purpose is to work when everything else does not. A role that reads
    as configured and is not is worse than an absent one — the absence is at
    least visible before the emergency.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.trusted_account_ids) > 0
    error_message = "trusted_account_ids is empty, so this break-glass role would trust nobody and be assumable by nobody. Name the account that holds your emergency operators — break-glass exists to survive THIS account's IAM being broken, so a principal inside it cannot serve."
  }

  validation {
    condition     = !contains(var.trusted_account_ids, "123456789012")
    error_message = "trusted_account_ids still carries 123456789012, the placeholder for a management account that has not been provisioned. AWS would accept a trust policy naming it or reject it outright, and either way nobody can assume the role. Replace it with the real account id — see the component README."
  }
}

variable "notification_emails" {
  description = "Email addresses for break-glass usage notifications"
  type        = list(string)
  default     = []
}

variable "paging_endpoint_parameter" {
  description = "Name of an SSM String parameter in this account holding the paging service's HTTPS integration URL. Set, the break-glass alert topic, which fires when the break-glass role is assumed, subscribes it over HTTPS. The URL stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. Empty pages no one."
  type        = string
  default     = ""

  validation {
    condition     = var.paging_endpoint_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.paging_endpoint_parameter))
    error_message = "paging_endpoint_parameter must be an SSM parameter name: a path starting with /."
  }
}

variable "alert_email_parameter" {
  description = "Name of an SSM String parameter in this account holding the alert email address. Set, the break-glass alert topic subscribes it, beside any literal addresses. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. AWS emails a confirmation link that the address must follow before it receives anything. Empty adds no recipient."
  type        = string
  default     = ""

  validation {
    condition     = var.alert_email_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.alert_email_parameter))
    error_message = "alert_email_parameter must be an SSM parameter name: a path starting with /."
  }
}

variable "max_session_duration" {
  description = "Maximum session duration in seconds for break-glass role"
  type        = number
  default     = 3600
}

variable "enable_permissions_boundary" {
  description = "Enable permissions boundary on break-glass role"
  type        = bool
  default     = true
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}
