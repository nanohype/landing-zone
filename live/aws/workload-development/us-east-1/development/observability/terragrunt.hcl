include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/observability.hcl"
  merge_strategy = "deep"
}

# No paging_endpoint_parameter: nothing publishes to these topics here. The
# cluster alarms are off, and managed-monitoring routes Alertmanager to the
# topics in staging and production only.
inputs = {
  enable_cluster_alarms = false
  enable_dashboard      = true
  alert_email_endpoints = []
}
