################################################################################
# Bedrock guardrail — the one guardrail every agent-platform model call carries
#
# The account's guardrail for the agent platform: content filters on prompts and
# responses, a prompt-attack filter on prompts, and a personal-information filter
# that handles each PII type pii_entity_actions names, on prompts and on responses
# separately. A model call names it with
# guardrailIdentifier and guardrailVersion (InvokeModel's headers, or Converse's
# guardrailConfig). agent-iam can hold every tenant model call to it: with
# enforce_bedrock_guardrail on, the tenant baseline grants Bedrock invocation only
# with one of its numbered versions, and the tenant boundary denies invocation
# without one.
#
# Environment-scoped and cluster-independent, like model-import: one guardrail
# serves every cluster in the environment, so it depends on nothing and applies
# before agent-iam reads its ARN.
################################################################################

locals {
  name = "${var.environment}-agent-platform"

  # /<repo>/<environment>/<component>/<key>, the prefix shape
  # nanohype/standards/resource-naming.json requires and model-import uses. The
  # operator's SSMRead statement already covers /eks-agent-platform/*.
  ssm_prefix = "/eks-agent-platform/${var.environment}/bedrock-guardrail"

  # The categories Bedrock filters on prompts and on responses alike.
  content_filters = ["HATE", "INSULTS", "MISCONDUCT", "SEXUAL", "VIOLENCE"]

  tags = merge(var.tags, {
    Component = "bedrock-guardrail"
    Team      = var.team
  })
}

resource "aws_bedrock_guardrail" "this" {
  name                      = local.name
  description               = "Content, prompt-attack and personal-information filters on every agent-platform model call in ${var.environment}"
  blocked_input_messaging   = var.blocked_input_messaging
  blocked_outputs_messaging = var.blocked_outputs_messaging

  content_policy_config {
    dynamic "filters_config" {
      for_each = local.content_filters
      content {
        type            = filters_config.value
        input_strength  = var.content_filter_strength
        output_strength = var.content_filter_strength
      }
    }

    # Bedrock filters prompt attacks on the prompt alone, and refuses any
    # response strength but NONE for this filter.
    filters_config {
      type            = "PROMPT_ATTACK"
      input_strength  = var.prompt_attack_strength
      output_strength = "NONE"
    }
  }

  # Personal information found in a prompt or in a response, each handled on its
  # own: ANONYMIZE replaces it with its type's tag, BLOCK refuses the call with the
  # blocked messaging, and NONE lets it through and records it in the trace. The
  # API requires action beside the two, and this component sets it to the stronger
  # of them, so a
  # reader of action alone never sees a weaker filter than either direction runs.
  #
  # The provider holds the entities as an ordered list and compares them in order,
  # and Bedrock returns them in the order they were sent: the provider's own
  # acceptance test sends NAME, DRIVER_ID, USERNAME and plans empty after the
  # apply. for_each over a map takes the keys in lexical order, so every plan sends
  # them in the same order, and a plan after an apply is empty rather than updating
  # the guardrail and publishing a new version each time.
  sensitive_information_policy_config {
    dynamic "pii_entities_config" {
      for_each = var.pii_entity_actions
      content {
        type          = pii_entities_config.key
        input_action  = pii_entities_config.value.input
        output_action = pii_entities_config.value.output
        action = [
          for a in ["BLOCK", "ANONYMIZE", "NONE"] : a
          if contains([pii_entities_config.value.input, pii_entities_config.value.output], a)
        ][0]
      }
    }
  }

  tags = local.tags
}

# A model call names a numbered version, and a numbered version never changes:
# it is a snapshot of the guardrail when it was published. A change to what the
# guardrail filters, or to what it answers with, publishes a new one. The version
# before it stays (skip_destroy), so a caller still naming it keeps working until
# it reads the new version from SSM; destroying the guardrail removes them all.
#
# The trigger names the attributes that define the guardrail rather than the
# resource: root.hcl stamps a per-commit Revision tag, so every CI apply updates
# the resource's tags, and a version published per tag change would be churn
# with nothing behind it.
resource "aws_bedrock_guardrail_version" "this" {
  guardrail_arn = aws_bedrock_guardrail.this.guardrail_arn
  description   = "Published by the bedrock-guardrail component"
  skip_destroy  = true

  lifecycle {
    replace_triggered_by = [
      aws_bedrock_guardrail.this.content_policy_config,
      aws_bedrock_guardrail.this.sensitive_information_policy_config,
      aws_bedrock_guardrail.this.blocked_input_messaging,
      aws_bedrock_guardrail.this.blocked_outputs_messaging,
    ]
  }
}

################################################################################
# SSM discovery — where a Bedrock caller reads what to name in a model call
################################################################################

resource "aws_ssm_parameter" "guardrail_arn" {
  name  = "${local.ssm_prefix}/guardrail_arn"
  type  = "String"
  value = aws_bedrock_guardrail.this.guardrail_arn
  tags  = local.tags
}

resource "aws_ssm_parameter" "guardrail_version" {
  name  = "${local.ssm_prefix}/guardrail_version"
  type  = "String"
  value = aws_bedrock_guardrail_version.this.version
  tags  = local.tags
}
