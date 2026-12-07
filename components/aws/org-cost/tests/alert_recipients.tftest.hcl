# Alert recipients, asserted on the account's alert email parameter: every budget
# notification and the anomaly subscription reach the address it holds, and a
# threshold or an anomaly monitor with no recipient at all is refused at plan.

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

# The alert email parameter is a recipient of every budget notification and of the
# anomaly subscription, so a leaf needs no address of its own.
run "alert_email_parameter_reaches_every_budget_and_anomaly_alert" {
  command = plan

  variables {
    budget_alert_emails   = []
    alert_email_parameter = "/eks-agent-platform/org/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call@example.com"
    }
  }

  assert {
    condition = alltrue([
      for n in aws_budgets_budget.org_monthly.notification :
      toset(n.subscriber_email_addresses) == toset(["on-call@example.com"])
    ])
    error_message = "every budget notification must reach the address the parameter holds"
  }

  assert {
    condition = (
      length(aws_ce_anomaly_subscription.this[0].subscriber) == 1
      && alltrue([
        for s in aws_ce_anomaly_subscription.this[0].subscriber :
        s.type == "EMAIL" && s.address == "on-call@example.com"
      ])
    )
    error_message = "the anomaly subscription must email the address the parameter holds"
  }
}

# A threshold with nobody to tell: AWS Budgets refuses the notification, but only at
# apply, so the plan refuses it first.
run "a_budget_threshold_without_a_recipient_is_refused" {
  command = plan

  variables {
    budget_alert_emails      = []
    enable_anomaly_detection = false
  }

  expect_failures = [var.budget_alert_thresholds]
}

run "anomaly_detection_without_a_recipient_is_refused" {
  command = plan

  variables {
    budget_alert_emails     = []
    budget_alert_thresholds = []
  }

  expect_failures = [var.enable_anomaly_detection]
}

run "alert_email_parameter_refuses_a_value_that_is_not_an_address" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/org/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call"
    }
  }

  expect_failures = [data.aws_ssm_parameter.alert_email]
}

run "alert_email_parameter_refuses_a_securestring" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/org/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "SecureString"
      value = "on-call@example.com"
    }
  }

  expect_failures = [data.aws_ssm_parameter.alert_email]
}
