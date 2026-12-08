terraform {
  source = "${dirname(find_in_parent_folders("cloud.hcl"))}/../..//components/aws/observability"
}

dependency "cluster" {
  config_path = "../cluster"
  mock_outputs = {
    cluster_name = "mock-eks"
  }
  mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? ["init", "validate", "plan", "destroy"] : ["init", "validate", "destroy"]
  mock_outputs_merge_strategy_with_state  = "shallow"
}

locals {
  # The cluster's observability tier, set once per environment in env.hcl, so
  # cluster-bootstrap and observability read the same value. An environment that
  # sets none passes nothing, and each component takes its default, floor.
  env  = read_terragrunt_config(find_in_parent_folders("env.hcl"))
  tier = try({ observability_tier = local.env.locals.observability_tier }, {})
}

inputs = merge({
  cluster_name = dependency.cluster.outputs.cluster_name
  team         = "sre"
}, local.tier)
