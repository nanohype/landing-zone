# Unit tests for shared-observability — the fleet-wide alarm destination. The contracts under
# test: three severity topics exist, they are SSE-KMS with the alert CMK, and both the topic
# policies and the CMK policy admit cross-account CloudWatch publishing scoped by
# aws:SourceOrgID — the org-membership grant that lets the fleet grow without an edit here, and
# the exact grant that otherwise breaks alarm delivery silently.
#
# aws:SourceOrgID (not aws:PrincipalOrgID) is the load-bearing choice: a service principal
# acting cross-account carries SourceOrgID, not PrincipalOrgID.
#
# Runs at command = plan against a mocked provider; every policy is jsonencode()'d from static
# inputs, so it renders for real at plan time.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "777777777777"
      arn        = "arn:aws:iam::777777777777:user/test"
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
  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:777777777777:key/mock"
    }
  }
  mock_resource "aws_sns_topic" {
    defaults = {
      arn = "arn:aws:sns:us-east-1:777777777777:mock"
    }
  }
}

variables {
  environment     = "shared"
  region          = "us-east-1"
  team            = "sre"
  organization_id = "o-abcdef1234"
}

# Three severity topics, each SSE-KMS with the alert CMK.
run "three_topics_encrypted_with_alert_cmk" {
  command = plan

  assert {
    condition     = length(aws_sns_topic.this) == 3
    error_message = "shared-observability must create three severity topics (critical/warning/info)"
  }

  assert {
    condition = alltrue([
      for t in aws_sns_topic.this : t.kms_master_key_id == aws_kms_key.alerts.arn
    ])
    error_message = "every central topic must be SSE-KMS with the alert CMK, or a cross-account alarm publish is dropped"
  }
}

# Each topic policy admits CloudWatch publishing scoped by aws:SourceOrgID — the org-membership
# grant. Not aws:SourceAccount (which would pin it to the shared-services account and drop every
# workload account's alarms), and not a bare wildcard.
run "topic_policies_are_org_scoped" {
  command = plan

  assert {
    condition = alltrue([
      for sev, pol in aws_sns_topic_policy.this : anytrue([
        for s in jsondecode(pol.policy).Statement :
        try(s.Principal.Service, "") == "cloudwatch.amazonaws.com"
        && contains(try(tolist(s.Action), [s.Action]), "SNS:Publish")
        && try(s.Condition.StringEquals["aws:SourceOrgID"], "") == "o-abcdef1234"
      ])
    ])
    error_message = "every central topic policy must admit cloudwatch.amazonaws.com SNS:Publish scoped by aws:SourceOrgID"
  }
}

# The alert CMK policy grants org CloudWatch the encrypt actions, scoped by aws:SourceOrgID.
run "alert_key_policy_is_org_scoped" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_kms_key.alerts.policy).Statement :
      s if try(s.Principal.Service, "") == "cloudwatch.amazonaws.com"
      && contains(try(tolist(s.Action), [s.Action]), "kms:GenerateDataKey*")
      && try(s.Condition.StringEquals["aws:SourceOrgID"], "") == "o-abcdef1234"
    ]) == 1
    error_message = "the alert CMK must grant org CloudWatch kms:GenerateDataKey* scoped by aws:SourceOrgID"
  }
}

# A malformed organization id is rejected at the boundary — an unscoped or typo'd org id would
# void the cross-account publish grant.
run "rejects_malformed_organization_id" {
  command = plan

  variables {
    organization_id = "not-an-org-id"
  }

  expect_failures = [var.organization_id]
}

# The fleet paging parameter: the central critical and warning topics subscribe
# the URL it holds, and info subscribes nothing.
run "paging_parameter_subscribes_the_central_critical_and_warning_topics" {
  command = plan

  variables {
    paging_endpoint_parameter = "/eks-agent-platform/shared/alerts/pager_url"
  }

  override_data {
    target = module.alert_recipients.data.aws_ssm_parameter.paging_endpoint[0]
    values = {
      type  = "String"
      value = "https://events.example.com/integration/abc123/enqueue"
    }
  }

  assert {
    condition     = toset(keys(module.alert_recipients.paged_topic_arns)) == toset(["critical", "warning"])
    error_message = "the fleet paging URL must subscribe exactly the critical and warning topics"
  }
}

run "paging_parameter_must_be_a_parameter_name" {
  command = plan

  variables {
    paging_endpoint_parameter = "shared/alerts/pager_url"
  }

  expect_failures = [var.paging_endpoint_parameter]
}
