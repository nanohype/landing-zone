output "alert_emails" {
  description = "The alert email address as a list: one entry when alert_email_parameter is set, none otherwise. For a caller that hands the address to a service directly, as AWS Budgets and Cost Anomaly Detection take it. Sensitive, as the parameter's value is."
  value       = data.aws_ssm_parameter.alert_email[*].value
  sensitive   = true
}

output "paged_topic_arns" {
  description = "The topics the paging endpoint is subscribed to, by the caller's key. Empty when no paging parameter is named."
  value       = { for k, s in aws_sns_topic_subscription.paging : k => s.topic_arn }
}

output "emailed_topic_arns" {
  description = "The topics the alert email is subscribed to, by the caller's key. Empty when no email parameter is named."
  value       = { for k, s in aws_sns_topic_subscription.email : k => s.topic_arn }
}
