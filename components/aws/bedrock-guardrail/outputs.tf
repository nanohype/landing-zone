output "guardrail_arn" {
  description = "ARN of the agent-platform guardrail, without a version. agent-iam's bedrock_guardrail_arn reads it, and with enforce_bedrock_guardrail on holds every tenant model call to one of its numbered versions."
  value       = aws_bedrock_guardrail.this.guardrail_arn
}

output "guardrail_id" {
  description = "ID of the agent-platform guardrail. A model call may name it as guardrailIdentifier in place of the ARN."
  value       = aws_bedrock_guardrail.this.guardrail_id
}

output "guardrail_version" {
  description = "The guardrail's latest numbered version, which a model call names as guardrailVersion."
  value       = aws_bedrock_guardrail_version.this.version
}

output "ssm_prefix" {
  description = "SSM prefix under which the guardrail's ARN (guardrail_arn) and latest version (guardrail_version) are published for Bedrock callers to read."
  value       = local.ssm_prefix
}
