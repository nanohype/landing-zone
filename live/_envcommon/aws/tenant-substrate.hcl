terraform {
  source = "${dirname(find_in_parent_folders("cloud.hcl"))}/../..//components/aws/tenant-substrate"
}

dependency "network" {
  config_path = "../network"
  mock_outputs = {
    vpc_id             = "vpc-mock"
    private_subnet_ids = ["subnet-1", "subnet-2", "subnet-3"]
    private_subnet_azs = ["us-east-1a", "us-east-1b", "us-east-1c"]
  }
  mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? ["init", "validate", "plan", "destroy"] : ["init", "validate", "destroy"]
  mock_outputs_merge_strategy_with_state  = "shallow"
}

dependency "cluster" {
  config_path = "../cluster"
  mock_outputs = {
    cluster_security_group_id = "sg-mock"
    node_security_group_id    = "sg-mocknode"
    cluster_name              = "mock-eks"
  }
  mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? ["init", "validate", "plan", "destroy"] : ["init", "validate", "destroy"]
  mock_outputs_merge_strategy_with_state  = "shallow"
}

# The environment's public zone and domain. A tenant whose Platform declares the
# ses capability sends from <tenant>.<domain>, verified with DKIM records in this
# zone; with no such tenant, nothing reads them.
dependency "dns" {
  config_path = "../dns"
  mock_outputs = {
    hosted_zone_id = "Z00000000000000MOCK"
    domain_name    = "mock.example.com"
  }
  mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? ["init", "validate", "plan", "destroy"] : ["init", "validate", "destroy"]
  mock_outputs_merge_strategy_with_state  = "shallow"
}

inputs = {
  vpc_id             = dependency.network.outputs.vpc_id
  private_subnet_ids = dependency.network.outputs.private_subnet_ids
  private_subnet_azs = dependency.network.outputs.private_subnet_azs
  cluster_sg_id      = dependency.cluster.outputs.cluster_security_group_id
  # The NODE security group, not the cluster one. Pods egress through the node's
  # ENI, so the node SG is the source address a datastore's ingress rule sees. The
  # cluster SG is attached to the control plane's ENIs and admits nothing a
  # workload sends — an RDS cluster allowing it accepts connections from nobody,
  # while every gate reports the substrate healthy.
  node_sg_id   = dependency.cluster.outputs.node_security_group_id
  cluster_name = dependency.cluster.outputs.cluster_name
  team         = "platform"

  ses_hosted_zone_id = dependency.dns.outputs.hosted_zone_id
  ses_parent_domain  = dependency.dns.outputs.domain_name

  # Rendered from the Platform CRs by the factory; empty until the first tenant
  # declares datastores.
  tenants = {}
}
