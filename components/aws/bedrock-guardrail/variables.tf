variable "environment" {
  description = "Environment name (development, staging, production). A segment of the guardrail's name and of its SSM discovery prefix, so two environments sharing one account do not collide."
  type        = string

  # Format contract, not a closed enum — same rationale as the other components.
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase, start with a letter, and contain only letters, digits, and hyphens."
  }

  # Bedrock caps a guardrail name at 50 characters, and the name is
  # <env>-agent-platform. Refused here rather than by Bedrock at apply.
  validation {
    condition     = length("${var.environment}-agent-platform") <= 50
    error_message = "environment is too long: '<env>-agent-platform' must fit Bedrock's 50-character guardrail name limit, so environment has at most 35 characters."
  }
}

# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here. The guardrail is created in the provider's region, which root.hcl sets from the same value.
# tflint-ignore: terraform_unused_declarations
variable "region" {
  description = "AWS region. A guardrail is regional, and a model call can name only a guardrail in the region it calls."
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

variable "content_filter_strength" {
  description = "Strength of the guardrail's content filters (HATE, INSULTS, MISCONDUCT, SEXUAL, VIOLENCE), applied to prompts and to responses alike. HIGH blocks the most content; LOW the least."
  type        = string
  default     = "HIGH"

  # NONE is left out: a filter set to NONE filters nothing, and turning the
  # guardrail off is agent-iam's enforce_bedrock_guardrail, not a strength.
  validation {
    condition     = contains(["LOW", "MEDIUM", "HIGH"], var.content_filter_strength)
    error_message = "content_filter_strength must be LOW, MEDIUM or HIGH."
  }
}

variable "prompt_attack_strength" {
  description = "Strength of the guardrail's prompt-attack filter (jailbreaks and prompt injection). Bedrock applies it to prompts only, so it has no response strength."
  type        = string
  default     = "HIGH"

  validation {
    condition     = contains(["LOW", "MEDIUM", "HIGH"], var.prompt_attack_strength)
    error_message = "prompt_attack_strength must be LOW, MEDIUM or HIGH."
  }
}

variable "blocked_input_messaging" {
  description = "The text a caller receives in place of a model response when the guardrail blocks the prompt."
  type        = string
  default     = "This request was blocked by the platform's content policy."

  # Bedrock accepts 1 to 500 characters, and refuses anything else at apply.
  validation {
    condition     = length(var.blocked_input_messaging) >= 1 && length(var.blocked_input_messaging) <= 500
    error_message = "blocked_input_messaging must be 1 to 500 characters."
  }
}

variable "blocked_outputs_messaging" {
  description = "The text a caller receives in place of a model response when the guardrail blocks the response."
  type        = string
  default     = "The response was blocked by the platform's content policy."

  validation {
    condition     = length(var.blocked_outputs_messaging) >= 1 && length(var.blocked_outputs_messaging) <= 500
    error_message = "blocked_outputs_messaging must be 1 to 500 characters."
  }
}
