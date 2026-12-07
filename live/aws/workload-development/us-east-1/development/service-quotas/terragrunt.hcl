include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/service-quotas.hcl"
  merge_strategy = "deep"
}

inputs = {
  quota_threshold_percent = 80

  # The account's alert recipients, held in its SSM parameter store rather than
  # here (docs/operations.md, Alert recipients). A quota near its limit
  # emails it.
  # The plan fails while a named parameter is missing.
  alert_email_parameter = "/eks-agent-platform/development/alerts/email"
}
