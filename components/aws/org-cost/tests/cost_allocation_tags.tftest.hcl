# Cost allocation tags: a key activates once listed, and none by default.
#
# AWS lists a tag key only after a resource carrying it has billed, so the
# component cannot activate one ahead of time; what it can hold is that every
# key it is given is activated, and that it activates nothing it is not given.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/test"
      user_id    = "AIDTEST"
    }
  }
  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
  mock_resource "aws_ce_anomaly_monitor" {
    defaults = {
      arn = "arn:aws:ce::123456789012:anomalymonitor/00000000-0000-0000-0000-000000000000"
    }
  }
}

variables {
  environment         = "org"
  region              = "us-east-1"
  team                = "platform"
  tags                = {}
  org_budget_limit    = 10000
  budget_alert_emails = ["cost-alerts@example.com"]
  enable_cur_export   = false
}

run "no_key_is_activated_by_default" {
  command = plan

  assert {
    condition     = length(aws_ce_cost_allocation_tag.this) == 0
    error_message = "with no cost_allocation_tag_keys, no cost allocation tag may be activated"
  }
}

run "each_key_given_is_activated" {
  command = plan

  variables {
    cost_allocation_tag_keys = ["karpenter.sh/nodepool", "PlatformId"]
  }

  assert {
    condition = (
      toset(keys(aws_ce_cost_allocation_tag.this)) == toset(["karpenter.sh/nodepool", "PlatformId"])
      && alltrue([for t in values(aws_ce_cost_allocation_tag.this) : t.status == "Active"])
      && aws_ce_cost_allocation_tag.this["karpenter.sh/nodepool"].tag_key == "karpenter.sh/nodepool"
    )
    error_message = "every key in cost_allocation_tag_keys must be activated, as itself"
  }
}

run "an_empty_key_is_refused" {
  command = plan

  variables {
    cost_allocation_tag_keys = [""]
  }

  expect_failures = [var.cost_allocation_tag_keys]
}
