# Unit tests for bedrock-guardrail — the one guardrail every agent-platform model
# call carries, and the SSM parameters a Bedrock caller reads to name it.
#
# Runs against a mocked AWS provider (no account, no network). What the guardrail
# filters is built from variables in config, so it is known at plan; the apply
# runs give the mocked ARN and version values to publish and assert.

mock_provider "aws" {
  mock_resource "aws_bedrock_guardrail" {
    defaults = {
      guardrail_arn = "arn:aws:bedrock:us-east-1:123456789012:guardrail/mockguardrail"
      guardrail_id  = "mockguardrail"
    }
  }
  mock_resource "aws_bedrock_guardrail_version" {
    defaults = {
      version = "1"
    }
  }
}

variables {
  environment = "development"
  region      = "us-east-1"
}

run "guardrail_filters_every_content_category_and_prompt_attacks" {
  command = plan

  assert {
    condition     = aws_bedrock_guardrail.this.name == "development-agent-platform"
    error_message = "the guardrail must be named <environment>-agent-platform"
  }

  assert {
    condition = toset([
      for f in aws_bedrock_guardrail.this.content_policy_config[0].filters_config : f.type
    ]) == toset(["HATE", "INSULTS", "MISCONDUCT", "SEXUAL", "VIOLENCE", "PROMPT_ATTACK"])
    error_message = "the guardrail must filter every content category, and prompt attacks"
  }

  assert {
    condition = alltrue([
      for f in aws_bedrock_guardrail.this.content_policy_config[0].filters_config :
      f.input_strength == "HIGH" && f.output_strength == "HIGH" if f.type != "PROMPT_ATTACK"
    ])
    error_message = "by default every content filter must block at HIGH, on prompts and on responses"
  }

  assert {
    condition = length([
      for f in aws_bedrock_guardrail.this.content_policy_config[0].filters_config : f
      if f.type == "PROMPT_ATTACK" && f.input_strength == "HIGH" && f.output_strength == "NONE"
    ]) == 1
    error_message = "the prompt-attack filter must block at HIGH on prompts, and carry NONE on responses, the only response strength Bedrock accepts for it"
  }
}

run "strengths_follow_their_inputs" {
  command = plan

  variables {
    content_filter_strength = "MEDIUM"
    prompt_attack_strength  = "LOW"
  }

  assert {
    condition = alltrue([
      for f in aws_bedrock_guardrail.this.content_policy_config[0].filters_config :
      f.input_strength == "MEDIUM" && f.output_strength == "MEDIUM" if f.type != "PROMPT_ATTACK"
    ])
    error_message = "content_filter_strength must set every content filter, on prompts and on responses"
  }

  assert {
    condition = length([
      for f in aws_bedrock_guardrail.this.content_policy_config[0].filters_config : f
      if f.type == "PROMPT_ATTACK" && f.input_strength == "LOW" && f.output_strength == "NONE"
    ]) == 1
    error_message = "prompt_attack_strength must set the prompt-attack filter's prompt strength, and nothing else"
  }
}

# NONE filters nothing. Turning the guardrail off is agent-iam's
# enforce_bedrock_guardrail, not a strength.
run "a_content_strength_of_none_is_refused" {
  command = plan

  variables {
    content_filter_strength = "NONE"
  }

  expect_failures = [var.content_filter_strength]
}

run "a_prompt_attack_strength_of_none_is_refused" {
  command = plan

  variables {
    prompt_attack_strength = "NONE"
  }

  expect_failures = [var.prompt_attack_strength]
}

# Bedrock caps a guardrail name at 50 characters: <env>-agent-platform leaves the
# environment 35. The longest one plans; one more character is refused at plan.
run "the_longest_environment_the_name_leaves_plans" {
  command = plan

  variables {
    environment = "e2345678901234567890123456789012345"
  }

  assert {
    condition     = length(aws_bedrock_guardrail.this.name) == 50
    error_message = "a 35-character environment must give a 50-character guardrail name"
  }
}

run "an_environment_too_long_for_the_name_is_refused" {
  command = plan

  variables {
    environment = "e23456789012345678901234567890123456"
  }

  expect_failures = [var.environment]
}

run "an_empty_blocked_message_is_refused" {
  command = plan

  variables {
    blocked_outputs_messaging = ""
  }

  expect_failures = [var.blocked_outputs_messaging]
}

# A model call names the guardrail by ARN and a numbered version. Both are
# published under the environment's prefix, the version from the version
# resource rather than the guardrail's own DRAFT marker.
run "the_guardrail_and_its_version_are_published_for_callers" {
  command = apply

  assert {
    condition     = aws_bedrock_guardrail_version.this.guardrail_arn == aws_bedrock_guardrail.this.guardrail_arn
    error_message = "the published version must be a version of this guardrail"
  }

  assert {
    condition     = aws_bedrock_guardrail_version.this.skip_destroy
    error_message = "a superseded version must stay, so a caller still naming it keeps working until it reads the new one"
  }

  assert {
    condition = (
      aws_ssm_parameter.guardrail_arn.name == "/eks-agent-platform/development/bedrock-guardrail/guardrail_arn"
      && aws_ssm_parameter.guardrail_arn.value == "arn:aws:bedrock:us-east-1:123456789012:guardrail/mockguardrail"
    )
    error_message = "the guardrail's ARN must be published at /eks-agent-platform/<environment>/bedrock-guardrail/guardrail_arn"
  }

  assert {
    condition = (
      aws_ssm_parameter.guardrail_version.name == "/eks-agent-platform/development/bedrock-guardrail/guardrail_version"
      && aws_ssm_parameter.guardrail_version.value == "1"
      && output.guardrail_version == "1"
    )
    error_message = "the guardrail's numbered version must be published at /eks-agent-platform/<environment>/bedrock-guardrail/guardrail_version, and output"
  }
}

# The personal-information filter, per direction. By default an email address or a
# phone number reaches the model, so an agent can act on one, and is masked in a
# response; a card number is masked both ways; and an AWS access key, an AWS secret
# key or a US social security number is blocked both ways.
run "the_guardrail_filters_personal_information" {
  command = plan

  assert {
    condition = {
      for e in aws_bedrock_guardrail.this.sensitive_information_policy_config[0].pii_entities_config :
      e.type => { input = e.input_action, output = e.output_action, action = e.action }
      } == {
      AWS_ACCESS_KEY            = { input = "BLOCK", output = "BLOCK", action = "BLOCK" }
      AWS_SECRET_KEY            = { input = "BLOCK", output = "BLOCK", action = "BLOCK" }
      CREDIT_DEBIT_CARD_NUMBER  = { input = "ANONYMIZE", output = "ANONYMIZE", action = "ANONYMIZE" }
      EMAIL                     = { input = "NONE", output = "ANONYMIZE", action = "ANONYMIZE" }
      PHONE                     = { input = "NONE", output = "ANONYMIZE", action = "ANONYMIZE" }
      US_SOCIAL_SECURITY_NUMBER = { input = "BLOCK", output = "BLOCK", action = "BLOCK" }
    }
    error_message = "by default the guardrail must let email addresses and phone numbers into a prompt and mask them in a response, mask card numbers both ways, and block AWS keys and US social security numbers both ways"
  }
}

run "pii_actions_follow_their_input" {
  command = plan

  variables {
    pii_entity_actions = {
      NAME    = { input = "ANONYMIZE", output = "BLOCK" }
      ADDRESS = { input = "ANONYMIZE", output = "NONE" }
    }
  }

  assert {
    condition = {
      for e in aws_bedrock_guardrail.this.sensitive_information_policy_config[0].pii_entities_config :
      e.type => { input = e.input_action, output = e.output_action, action = e.action }
      } == {
      ADDRESS = { input = "ANONYMIZE", output = "NONE", action = "ANONYMIZE" }
      NAME    = { input = "ANONYMIZE", output = "BLOCK", action = "BLOCK" }
    }
    error_message = "the guardrail must filter exactly the PII types pii_entity_actions names, each direction with its own action, and action must carry the stronger of the two"
  }
}

# The provider compares the entities in order, and Bedrock returns them in the
# order sent, so the order must not change between plans: the map's keys, sorted.
run "pii_entities_are_sent_in_a_stable_order" {
  command = plan

  variables {
    pii_entity_actions = {
      PHONE = { input = "NONE", output = "ANONYMIZE" }
      EMAIL = { input = "NONE", output = "ANONYMIZE" }
      NAME  = { input = "ANONYMIZE", output = "ANONYMIZE" }
    }
  }

  assert {
    condition = [
      for e in aws_bedrock_guardrail.this.sensitive_information_policy_config[0].pii_entities_config : e.type
    ] == ["EMAIL", "NAME", "PHONE"]
    error_message = "the guardrail must send its PII entities in their types' lexical order, the same at every plan"
  }
}

run "an_unknown_pii_action_is_refused" {
  command = plan

  variables {
    pii_entity_actions = { EMAIL = { input = "MASK", output = "ANONYMIZE" } }
  }

  expect_failures = [var.pii_entity_actions]
}

run "a_pii_type_that_is_none_both_ways_is_refused" {
  command = plan

  variables {
    pii_entity_actions = { EMAIL = { input = "NONE", output = "NONE" } }
  }

  expect_failures = [var.pii_entity_actions]
}

run "an_unknown_pii_type_is_refused" {
  command = plan

  variables {
    pii_entity_actions = { SOCIAL_SECURITY = { input = "BLOCK", output = "BLOCK" } }
  }

  expect_failures = [var.pii_entity_actions]
}

run "no_pii_types_is_refused" {
  command = plan

  variables {
    pii_entity_actions = {}
  }

  expect_failures = [var.pii_entity_actions]
}
