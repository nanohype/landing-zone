# Unit tests for governance's caller-boundary naming guards. governance is the
# tightest tenant namespace in the repo — its account-qualified guardrails bucket
# (<env>-governance-<tenant>-<account:12>-guardrails) leaves the least headroom —
# so it is where the no-doubled-env and bucket-length-budget validations are
# exercised. Runs at command = plan against a mocked provider (no AWS access): a
# variable validation fires during variable evaluation, before any provider call.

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
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock-role"
    }
  }
  # The tenant-module run below plans the whole ledger. The mock's random default
  # is not an ARN, and the event archive validates its source's ARN at plan.
  mock_resource "aws_cloudwatch_event_bus" {
    defaults = {
      arn = "arn:aws:events:us-east-1:123456789012:event-bus/mock"
    }
  }
  # The s3-bucket module validates the JSON of the policy documents it merges;
  # the mock's placeholder is not JSON. No assertion here reads a bucket policy.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  environment   = "development"
  region        = "us-east-1"
  vpc_id        = "vpc-0123456789abcdef0"
  cluster_sg_id = "sg-0123456789abcdef0"
  cluster_name  = "development-platform"
  team          = "platform"
}

# The guards are pure string checks on var.tenants keys, evaluated during
# variable evaluation before any resource is planned — so each negative case
# fails fast at the validation. The positive direction (a short, non-env key is
# accepted) is covered by the pipeline suite, whose passing runs are keyed "t1"
# against the identical guard.

# no-doubled-env: a tenant keyed with the environment token composes into a
# doubled "development-governance-development-..." name. The var.tenants
# validation must reject it.
run "rejects_tenant_key_equal_to_environment" {
  command = plan

  variables {
    tenants = {
      development = {}
    }
  }

  expect_failures = [var.tenants]
}

# no-doubled-env: a tenant key prefixed with "<env>-" is the same defect.
run "rejects_tenant_key_prefixed_with_environment" {
  command = plan

  variables {
    tenants = {
      "development-audit" = {}
    }
  }

  expect_failures = [var.tenants]
}

# bucket-global-uniqueness budget: at environment "development" (11 chars) the
# guardrails bucket leaves 16 chars for the tenant key (63 - 11 - 36). A 17-char
# key passes the RFC-1123 charset regex (<= 24) but overflows the 63-char S3
# name, so only the component-level length validation can catch it.
run "rejects_tenant_key_that_overflows_bucket_budget" {
  command = plan

  variables {
    tenants = {
      aaaaaaaaaaaaaaaaa = {} # 17 chars
    }
  }

  expect_failures = [var.tenants]
}

# ── the per-tenant audit ledger ──────────────────────────────────────────────
#
# The audit bucket, the audit and cost tables and the audit-writer role are the
# record a tenant's model use is reconstructed from, so what may write to them,
# and what protects them, is the contract. These runs test the tenant module
# directly, which is where those resources live.
#
# The writer's grant is compared as a whole action set: a Delete*, Update* or
# Get* verb, or any other addition, fails it. The set holds
# dynamodb:BatchWriteItem, which carries DeleteRequest as well as PutRequest, so
# the IAM layer alone does not make the tables append-only. This run pins the
# grant as it is; narrowing it belongs to the tenant-isolation work.
run "audit_ledger_is_written_by_a_narrow_role_and_protected_outside_development" {
  command = plan

  module {
    source = "./modules/tenant"
  }

  variables {
    environment           = "staging"
    region                = "us-east-1"
    account_id            = "123456789012"
    tenant_id             = "acme"
    cluster_name          = "staging-platform"
    force_destroy_buckets = false
    tenant_config         = {}
    tags                  = {}
  }

  assert {
    condition = toset(flatten([
      for s in jsondecode(module.audit_writer_irsa.role_policy_json).Statement : s.Action
      ])) == toset([
      "s3:PutObject",
      "kms:GenerateDataKey", "kms:Encrypt",
      "dynamodb:PutItem", "dynamodb:BatchWriteItem",
      "cloudwatch:PutMetricData", "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents",
      "events:PutEvents",
    ])
    error_message = "the audit writer's grant must be exactly the write verbs it needs: no delete, update or read on the ledger"
  }

  # Each ledger grant names only its own ledger resource.
  assert {
    condition = alltrue([
      for s in jsondecode(module.audit_writer_irsa.role_policy_json).Statement : (
        contains(s.Action, "s3:PutObject") ? s.Resource == ["${module.audit_bucket.s3_bucket_arn}/*"] :
        contains(s.Action, "kms:Encrypt") ? s.Resource == [aws_kms_key.audit.arn] :
        contains(s.Action, "dynamodb:PutItem") ? s.Resource == [aws_dynamodb_table.audit.arn, aws_dynamodb_table.cost.arn] :
        true
      )
    ])
    error_message = "the audit writer may put objects only in the audit bucket, encrypt only with the audit key, and write only the audit and cost tables"
  }

  assert {
    condition     = aws_dynamodb_table.audit.deletion_protection_enabled == true && aws_dynamodb_table.cost.deletion_protection_enabled == true
    error_message = "outside development, with no teardown lever, the audit and cost tables must refuse deletion"
  }

  assert {
    condition     = aws_dynamodb_table.audit.point_in_time_recovery[0].enabled == true && aws_dynamodb_table.cost.point_in_time_recovery[0].enabled == true
    error_message = "the audit and cost tables must keep point-in-time recovery by default"
  }

  assert {
    condition     = aws_kms_key.audit.enable_key_rotation == true && aws_kms_key.audit.deletion_window_in_days == 30
    error_message = "the audit key must rotate and keep the 30-day deletion window"
  }
}

# ── permissions boundary: every tenant workload identity carries the caller's boundary ──
#
# None by default: an unset input reaches IAM as no boundary, never as an empty string. A
# value that is not a policy ARN is refused at plan rather than by IAM at apply. The count
# pins every identity the tenant creates (audit-writer and governance-api), so one that
# stops reporting cannot pass by omission.
run "workload_identities_carry_no_boundary_by_default" {
  command = plan

  variables {
    tenants = {
      t1 = {}
    }
  }

  assert {
    condition     = length(module.tenant["t1"].permissions_boundaries) == 2 && alltrue([for id, b in module.tenant["t1"].permissions_boundaries : b == null])
    error_message = "with permissions_boundary_arn unset, none of the tenant's two workload identities may carry a boundary"
  }
}

run "workload_identities_carry_the_boundary_they_are_given" {
  command = plan

  variables {
    tenants = {
      t1 = {}
    }
    permissions_boundary_arn = "arn:aws:iam::123456789012:policy/platform-boundary"
  }

  assert {
    condition     = length(module.tenant["t1"].permissions_boundaries) == 2 && alltrue([for id, b in module.tenant["t1"].permissions_boundaries : b == "arn:aws:iam::123456789012:policy/platform-boundary"])
    error_message = "every one of the tenant's two workload identities must carry the permissions boundary it is given"
  }
}

run "a_boundary_that_is_not_a_policy_arn_is_refused" {
  command = plan

  variables {
    tenants = {
      t1 = {}
    }
    permissions_boundary_arn = "platform-boundary"
  }

  expect_failures = [var.permissions_boundary_arn]
}

# ── tenant roles: CloudWatch Logs held to the tenant ────────────────────────────
#
# Both tenant roles' CloudWatch Logs grants name only the log groups under the
# tenant's own /<prefix>/ path. CloudWatch metrics support no resource-level
# permissions, so the metric grant alone stays on "*".
run "tenant_roles_write_only_their_own_log_groups" {
  command = plan

  module {
    source = "./modules/tenant"
  }

  variables {
    environment           = "staging"
    region                = "us-east-1"
    account_id            = "123456789012"
    tenant_id             = "acme"
    cluster_name          = "staging-platform"
    force_destroy_buckets = false
    tenant_config         = {}
    tags                  = {}
  }

  assert {
    condition = length(flatten([
      for doc in [module.audit_writer_irsa.role_policy_json, module.governance_api_irsa.role_policy_json] : [
        for s in jsondecode(doc).Statement : s if anytrue([for a in flatten([s.Action]) : startswith(a, "logs:")])
      ]
    ])) == 2
    error_message = "the audit writer and the governance API must each hold one CloudWatch Logs statement"
  }

  assert {
    condition = alltrue(flatten([
      for doc in [module.audit_writer_irsa.role_policy_json, module.governance_api_irsa.role_policy_json] : [
        for s in jsondecode(doc).Statement : toset(flatten([s.Resource])) == toset([
          "arn:aws:logs:us-east-1:123456789012:log-group:/staging-governance-acme/*",
          "arn:aws:logs:us-east-1:123456789012:log-group:/staging-governance-acme/*:log-stream:*",
        ])
        if anytrue([for a in flatten([s.Action]) : startswith(a, "logs:")])
      ]
    ]))
    error_message = "a tenant role's CloudWatch Logs grant must name only the log groups under the tenant's own /<prefix>/ path, and their streams"
  }

  assert {
    condition = alltrue(flatten([
      for doc in [module.audit_writer_irsa.role_policy_json, module.governance_api_irsa.role_policy_json] : [
        for s in jsondecode(doc).Statement : alltrue([for a in flatten([s.Action]) : startswith(a, "cloudwatch:")])
        if contains(flatten([s.Resource]), "*")
      ]
    ]))
    error_message = "only CloudWatch metric actions, which support no resource-level permissions, may stay on \"*\""
  }
}
