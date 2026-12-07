include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/observability.hcl"
  merge_strategy = "deep"
}

inputs = {
  enable_cluster_alarms = true
  enable_dashboard      = true
  alert_email_endpoints = []

  # The on-call's paging integration URL, held in this account's SSM parameter
  # store rather than here (docs/operations.md, Alert recipients). The critical
  # and warning topics subscribe it, and the plan fails while it is missing.
  paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"
}
