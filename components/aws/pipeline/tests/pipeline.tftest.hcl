# Unit tests for pipeline — the per-tenant ingestion substrate. The security
# contract under test: the connector's MSK IAM-auth grant is scoped to THIS
# tenant's own serverless cluster (cluster/topic/group ARNs under the tenant's
# cluster name), never Resource=["*"]. Cross-tenant broker/topic access is the
# regression this bites. When MSK is disabled for a tenant, the kafka-cluster
# grant is omitted entirely.
#
# Runs at command = plan against a mocked AWS provider. The connector inline
# policy is jsonencode()'d inside the workload-identity child module and surfaced
# through tenant_outputs[<id>].connector_policy_json, so it renders for real at
# plan time. aws_caller_identity is mocked so the account-qualified kafka ARNs
# resolve; the s3-bucket modules' data.aws_iam_policy_document gets a valid empty
# JSON stub to unblock the plan.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/test"
      user_id    = "AIDTEST"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition          = "aws"
      dns_suffix         = "amazonaws.com"
      reverse_dns_prefix = "com.amazonaws"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock-role"
    }
  }
  # aws_batch_job_queue consumes the compute-environment .arn, ARN-validated at
  # plan — pin a valid one so the plan proceeds (irrelevant to the kafka scoping).
  mock_resource "aws_batch_compute_environment" {
    defaults = {
      arn = "arn:aws:batch:us-east-1:123456789012:compute-environment/mock"
    }
  }
}

variables {
  environment = "development"
  region      = "us-east-1"
  network = {
    vpc_id             = "vpc-0123456789abcdef0"
    ownership_mode     = "create"
    private_subnet_ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
    private_subnet_azs = ["us-east-1a", "us-east-1b"]
  }
  cluster_sg_id = "sg-0123456789abcdef0"
  node_sg_id    = "sg-0fedcba987654321f"
  cluster_name  = "development-platform"
  team          = "platform"
  tenants = {
    t1 = {}
  }
}

# MSK enabled (default): the connector's kafka-cluster grant is scoped to this
# tenant's own cluster/topic/group ARNs, never "*".
run "connector_kafka_scoped_to_tenant_cluster" {
  command = plan

  assert {
    condition = anytrue([
      for s in jsondecode(output.tenant_outputs["t1"].connector_policy_json).Statement :
      contains(s.Action, "kafka-cluster:Connect")
      && can(tolist(s.Resource))
      && contains(tolist(s.Resource), "arn:aws:kafka:us-east-1:123456789012:cluster/development-pipeline-t1/*")
      && contains(tolist(s.Resource), "arn:aws:kafka:us-east-1:123456789012:topic/development-pipeline-t1/*")
      && contains(tolist(s.Resource), "arn:aws:kafka:us-east-1:123456789012:group/development-pipeline-t1/*")
      && !contains(tolist(s.Resource), "*")
    ])
    error_message = "connector kafka-cluster grant must scope Resource to the tenant's own cluster/topic/group ARNs, never \"*\""
  }
}

# MSK disabled: the kafka-cluster grant is omitted entirely — the connector keeps
# no MSK access at all.
run "connector_kafka_omitted_when_msk_disabled" {
  command = plan

  variables {
    tenants = {
      t1 = { msk_enabled = false }
    }
  }

  assert {
    condition = alltrue([
      for s in jsondecode(output.tenant_outputs["t1"].connector_policy_json).Statement :
      !contains(try(s.Action, []), "kafka-cluster:Connect")
    ])
    error_message = "with MSK disabled the connector must carry no kafka-cluster grant"
  }
}

# no-doubled-env guard at the caller boundary: a tenant keyed with the environment
# token would compose into a doubled "development-pipeline-development-..." name. The
# var.tenants validation must reject it. (The passing runs above, keyed "t1", are the
# positive direction — a short non-env key is accepted. The bucket-length-budget
# overflow direction is exercised in the governance suite, the repo's tightest
# tenant namespace.)
run "rejects_tenant_key_equal_to_environment" {
  command = plan

  variables {
    tenants = {
      development = {}
    }
  }

  expect_failures = [var.tenants]
}

# A tenant key prefixed with "<env>-" is the same defect.
run "rejects_tenant_key_prefixed_with_environment" {
  command = plan

  variables {
    tenants = {
      "development-ingest" = {}
    }
  }

  expect_failures = [var.tenants]
}

# --- adopt-mode network preflight -------------------------------------------
# In adopt mode pipeline participates in a VPC it does not own. network-preflight.tf reads
# each private subnet and the cluster SG and asserts they reside in network.vpc_id. The
# overrides stand in for the AWS reads (data sources are gated on adopt mode, so create-mode
# runs above never execute them and need no mocks).

# Happy adopt path: every subnet and the cluster SG are in the adopted VPC, so the plan
# proceeds and the tenant substrate still renders. An un-indexed override_data target applies
# its values to every instance of the for_each/count data source.
run "adopt_mode_plans_with_matching_placement" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-adopt00000000000"
      ownership_mode     = "adopt"
      private_subnet_ids = ["subnet-adopt0000000a", "subnet-adopt0000000b"]
      private_subnet_azs = ["us-east-1a", "us-east-1b"]
    }
  }

  override_data {
    target = data.aws_subnet.placement
    values = { vpc_id = "vpc-adopt00000000000" }
  }
  override_data {
    target = data.aws_security_group.nodes
    values = { vpc_id = "vpc-adopt00000000000" }
  }

  assert {
    condition     = output.tenant_outputs["t1"].connector_policy_json != null
    error_message = "adopt-mode plan with matching placement must render the tenant substrate"
  }
}

# A private subnet from a different VPC must fail at plan, naming the subnet — the acceptance
# criterion for this plan. Every adopted subnet resolves to a foreign VPC; the cluster SG is
# in the adopted VPC so the only expected failure is the subnet placement postcondition.
run "adopt_mode_rejects_foreign_subnet" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-adopt00000000000"
      ownership_mode     = "adopt"
      private_subnet_ids = ["subnet-foreign00000a", "subnet-foreign00000b"]
      private_subnet_azs = ["us-east-1a", "us-east-1b"]
    }
  }

  override_data {
    target = data.aws_subnet.placement
    values = { vpc_id = "vpc-somewhere-else00" }
  }
  override_data {
    target = data.aws_security_group.nodes
    values = { vpc_id = "vpc-adopt00000000000" }
  }

  expect_failures = [data.aws_subnet.placement]
}

# A cluster security group from a different VPC must also fail at plan — a bare-id membership
# reference to an SG in another VPC would attach an MSK ingress rule that silently never
# matches.
run "adopt_mode_rejects_foreign_node_sg" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-adopt00000000000"
      ownership_mode     = "adopt"
      private_subnet_ids = ["subnet-adopt0000000a", "subnet-adopt0000000b"]
      private_subnet_azs = ["us-east-1a", "us-east-1b"]
    }
  }

  override_data {
    target = data.aws_subnet.placement
    values = { vpc_id = "vpc-adopt00000000000" }
  }
  override_data {
    target = data.aws_security_group.nodes
    values = { vpc_id = "vpc-somewhere-else00" }
  }

  expect_failures = [data.aws_security_group.nodes]
}

# AZ coverage is pipeline's own floor, checked in both modes: fewer than two distinct zones
# fails before MSK/Batch placement would.
run "rejects_single_az_coverage" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      ownership_mode     = "create"
      private_subnet_ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
      private_subnet_azs = ["us-east-1a", "us-east-1a"]
    }
  }

  expect_failures = [terraform_data.az_coverage]
}

# ── permissions boundary: every tenant workload identity carries the caller's boundary ──
#
# None by default: an unset input reaches IAM as no boundary, never as an empty string. A
# value that is not a policy ARN is refused at plan rather than by IAM at apply. The count
# pins every identity the tenant creates (worker, orchestrator and connector), so one that
# stops reporting cannot pass by omission.
run "workload_identities_carry_no_boundary_by_default" {
  command = plan

  assert {
    condition     = length(module.tenant["t1"].permissions_boundaries) == 3 && alltrue([for id, b in module.tenant["t1"].permissions_boundaries : b == null])
    error_message = "with permissions_boundary_arn unset, none of the tenant's three workload identities may carry a boundary"
  }
}

run "workload_identities_carry_the_boundary_they_are_given" {
  command = plan

  variables {
    permissions_boundary_arn = "arn:aws:iam::123456789012:policy/platform-boundary"
  }

  assert {
    condition     = length(module.tenant["t1"].permissions_boundaries) == 3 && alltrue([for id, b in module.tenant["t1"].permissions_boundaries : b == "arn:aws:iam::123456789012:policy/platform-boundary"])
    error_message = "every one of the tenant's three workload identities must carry the permissions boundary it is given"
  }
}

run "a_boundary_that_is_not_a_policy_arn_is_refused" {
  command = plan

  variables {
    permissions_boundary_arn = "platform-boundary"
  }

  expect_failures = [var.permissions_boundary_arn]
}
