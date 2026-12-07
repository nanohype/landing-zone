include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/org-security.hcl"
  merge_strategy = "deep"
}

inputs = {
  enable_guardduty    = true
  enable_security_hub = true

  guardduty_features = {
    s3_protection           = true
    eks_audit_logs          = true
    eks_runtime_monitoring  = true
    malware_protection      = true
    rds_login_events        = false
    lambda_network_activity = false
  }

  member_accounts = {}

  securityhub_standards = [
    "arn:aws:securityhub:::ruleset/cis-aws-foundations-benchmark/v/3.0.0",
    "arn:aws:securityhub:us-east-1::standards/aws-foundational-security-best-practices/v/1.0.0",
  ]

  enable_cross_region_aggregation = false
  alert_email_endpoints           = []

  # The account's alert recipients, held in its SSM parameter store rather than
  # here (docs/operations.md, Alert recipients). A high-severity GuardDuty or
  # critical Security Hub finding pages the on-call and emails the alert address.
  # The plan fails while a named parameter is missing.
  paging_endpoint_parameter = "/eks-agent-platform/org/alerts/pager_url"
  alert_email_parameter     = "/eks-agent-platform/org/alerts/email"
}
