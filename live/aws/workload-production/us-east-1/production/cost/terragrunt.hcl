include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/cost.hcl"
  merge_strategy = "deep"
}

inputs = {
  monthly_budget_limit     = 10000
  budget_alert_thresholds  = [50, 80, 100, 120]
  enable_anomaly_detection = true

  # The account's alert email, held in its SSM parameter store rather than here
  # (docs/operations.md, Alert recipients). Every budget threshold and the
  # anomaly subscription reach it, and the plan fails while it is missing.
  alert_email_parameter = "/eks-agent-platform/production/alerts/email"
}
