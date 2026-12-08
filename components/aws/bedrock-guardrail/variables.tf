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

variable "pii_entity_actions" {
  description = "What the guardrail does with each type of personal information it finds, keyed by Bedrock's PII entity type, in a prompt (input) and in a response (output): ANONYMIZE replaces it with the type's tag, BLOCK refuses the call with the blocked messaging, and NONE lets it through and records it in the trace. The default lets email addresses and phone numbers reach the model, so an agent can act on one, and masks them in responses; masks card numbers both ways; and blocks AWS access keys, AWS secret keys and US social security numbers both ways."
  type = map(object({
    input  = string
    output = string
  }))
  default = {
    AWS_ACCESS_KEY            = { input = "BLOCK", output = "BLOCK" }
    AWS_SECRET_KEY            = { input = "BLOCK", output = "BLOCK" }
    CREDIT_DEBIT_CARD_NUMBER  = { input = "ANONYMIZE", output = "ANONYMIZE" }
    EMAIL                     = { input = "NONE", output = "ANONYMIZE" }
    PHONE                     = { input = "NONE", output = "ANONYMIZE" }
    US_SOCIAL_SECURITY_NUMBER = { input = "BLOCK", output = "BLOCK" }
  }

  validation {
    condition = length(var.pii_entity_actions) > 0 && alltrue(flatten([
      for e in values(var.pii_entity_actions) : [for a in [e.input, e.output] : contains(["ANONYMIZE", "BLOCK", "NONE"], a)]
    ]))
    error_message = "pii_entity_actions must name at least one PII type, each with an input and an output action of ANONYMIZE, BLOCK or NONE."
  }

  # NONE both ways filters nothing, so the entry would read as a filter that is
  # not one.
  validation {
    condition     = alltrue([for e in values(var.pii_entity_actions) : !(e.input == "NONE" && e.output == "NONE")])
    error_message = "pii_entity_actions has a type that is NONE both ways, which filters nothing. Leave the type out instead."
  }

  # The types Bedrock's GuardrailPiiEntityConfig accepts; any other fails at
  # apply, after a plan that showed nothing.
  validation {
    condition = alltrue([for t in keys(var.pii_entity_actions) : contains([
      "ADDRESS",
      "AGE",
      "AWS_ACCESS_KEY",
      "AWS_SECRET_KEY",
      "CA_HEALTH_NUMBER",
      "CA_SOCIAL_INSURANCE_NUMBER",
      "CREDIT_DEBIT_CARD_CVV",
      "CREDIT_DEBIT_CARD_EXPIRY",
      "CREDIT_DEBIT_CARD_NUMBER",
      "DRIVER_ID",
      "EMAIL",
      "INTERNATIONAL_BANK_ACCOUNT_NUMBER",
      "IP_ADDRESS",
      "LICENSE_PLATE",
      "MAC_ADDRESS",
      "NAME",
      "PASSWORD",
      "PHONE",
      "PIN",
      "SWIFT_CODE",
      "UK_NATIONAL_HEALTH_SERVICE_NUMBER",
      "UK_NATIONAL_INSURANCE_NUMBER",
      "UK_UNIQUE_TAXPAYER_REFERENCE_NUMBER",
      "URL",
      "USERNAME",
      "US_BANK_ACCOUNT_NUMBER",
      "US_BANK_ROUTING_NUMBER",
      "US_INDIVIDUAL_TAX_IDENTIFICATION_NUMBER",
      "US_PASSPORT_NUMBER",
      "US_SOCIAL_SECURITY_NUMBER",
      "VEHICLE_IDENTIFICATION_NUMBER",
    ], t)])
    error_message = "pii_entity_actions has a key that is not a Bedrock PII entity type (EMAIL, PHONE, NAME, ADDRESS, US_SOCIAL_SECURITY_NUMBER, ...)."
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
