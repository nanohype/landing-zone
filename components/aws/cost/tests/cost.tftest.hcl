# Unit tests for cost's alert-topic encryption. AWS Cost Anomaly Detection
# publishes anomaly notifications to the cost-alerts SNS topic; the contract under
# test is that topic is SSE-KMS with a DEDICATED customer-managed key (not
# unencrypted, and not the AWS-managed alias/aws/sns — which cannot grant the
# costalerts service principal), and that the dedicated key's policy admits exactly
# that publisher, scoped to this account. Drop the encryption or swap in the managed
# key and the anomaly notification is either sent in the clear or silently dropped.
#
# Runs at command = plan against a mocked AWS provider. The topic's
# kms_master_key_id is wired to the key ARN and the key policy is jsonencode()'d, so
# both render for real at plan time.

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
  # The mock's random default isn't a parseable ARN; pin the key + topic so the
  # topic subscription and any downstream ARN-validated field plan cleanly.
  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:123456789012:key/mock"
    }
  }
  mock_resource "aws_sns_topic" {
    defaults = {
      arn = "arn:aws:sns:us-east-1:123456789012:mock"
    }
  }
  # The anomaly subscription's monitor_arn_list references the monitor's ARN.
  mock_resource "aws_ce_anomaly_monitor" {
    defaults = {
      arn = "arn:aws:ce::123456789012:anomalymonitor/mock"
    }
  }
}

variables {
  environment          = "development"
  region               = "us-east-1"
  team                 = "platform"
  monthly_budget_limit = 1000
  # A non-empty subscriber list so aws_ce_anomaly_subscription's required
  # subscriber block is present at plan.
  budget_alert_emails = ["ops@example.com"]
}

# The cost-alerts topic is SSE-KMS with its dedicated CMK — not unencrypted, not
# alias/aws/sns. Equality against the dedicated key's ARN bites both regressions:
# an unset kms_master_key_id (null) and a swap to the managed key.
run "cost_alerts_topic_is_sse_kms_with_dedicated_cmk" {
  command = plan

  assert {
    condition     = aws_sns_topic.cost_alerts.kms_master_key_id == aws_kms_key.cost_alerts.arn
    error_message = "cost-alerts topic must be SSE-KMS referencing its dedicated CMK ARN (never unencrypted or alias/aws/sns)"
  }
}

# The dedicated CMK's policy admits the Cost Anomaly publisher — the reason a
# dedicated key is required (the AWS-managed key cannot grant a service principal).
# The grant is SourceAccount-scoped so only this account's anomaly service can use it.
run "cost_alerts_key_admits_costalerts_publisher" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_kms_key.cost_alerts.policy).Statement :
      s if try(s.Principal.Service, "") == "costalerts.amazonaws.com"
      && contains(try(tolist(s.Action), [s.Action]), "kms:GenerateDataKey*")
      && try(s.Condition.StringEquals["aws:SourceAccount"], "") == "123456789012"
    ]) == 1
    error_message = "cost-alerts CMK policy must admit costalerts.amazonaws.com for kms:GenerateDataKey*, scoped by aws:SourceAccount"
  }
}

# The key admitting the publisher is half of it: Cost Anomaly Detection publishes
# only where the topic's own policy admits it.
run "cost_alerts_topic_admits_costalerts_publisher" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_sns_topic_policy.cost_alerts.policy).Statement :
      s if try(s.Principal.Service, "") == "costalerts.amazonaws.com"
      && try(s.Action, "") == "SNS:Publish"
      && try(s.Condition.StringEquals["aws:SourceAccount"], "") == "123456789012"
    ]) == 1
    error_message = "the cost-alerts topic's policy must admit costalerts.amazonaws.com to publish, scoped by aws:SourceAccount"
  }
}

# The monthly budget's cost filter must reference the environment, not carry the
# text of the expression that would have produced it. HCL escapes a literal "${"
# by doubling the dollar, so a filter written as a template renders as its own
# source — a 34-character string matching a tag value no resource carries. The
# budget applies clean, its actual and forecast stay at zero, and no percentage
# threshold can ever breach. Nothing else observes this: the plan is valid, and
# the failure is a filter that matches no line item rather than an error.
run "budget_cost_filter_resolves_the_environment" {
  command = plan

  assert {
    condition = anytrue([
      for f in aws_budgets_budget.monthly.cost_filter :
      f.name == "TagKeyValue" && contains(f.values, "user:Environment$development")
    ])
    error_message = "monthly budget cost_filter must resolve the environment into user:Environment$<environment>, not carry the text of an unevaluated template"
  }
}

# The alert email parameter is a recipient of every budget notification and of the
# anomaly subscription, so a leaf needs no address of its own. The checks on the
# parameter itself are modules/aws/alert-recipients' tests.
run "alert_email_parameter_reaches_every_budget_and_anomaly_alert" {
  command = plan

  variables {
    budget_alert_emails   = []
    alert_email_parameter = "/eks-agent-platform/production/alerts/email"
  }

  override_data {
    target = module.alert_recipients.data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call@example.com"
    }
  }

  assert {
    condition = alltrue([
      for n in aws_budgets_budget.monthly.notification :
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

  assert {
    condition = (
      length(module.alert_recipients.emailed_topic_arns) == 1
      && module.alert_recipients.emailed_topic_arns["cost_alerts"] == aws_sns_topic.cost_alerts.arn
    )
    error_message = "the cost-alerts topic must email the address the parameter holds"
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

run "alert_email_parameter_must_be_a_parameter_name" {
  command = plan

  variables {
    alert_email_parameter = "on-call@example.com"
  }

  expect_failures = [var.alert_email_parameter]
}

# Per-tenant anomaly monitors: one custom monitor per PlatformId, alerting the
# cost-alerts topic at once, the only frequency AWS delivers to a topic.
run "each_tenant_gets_a_monitor_on_its_platform_id" {
  command = plan

  variables {
    enable_tenant_anomaly_detection = true
    tenant_platform_ids             = ["development-platform-acme"]
  }

  assert {
    condition = (
      aws_ce_anomaly_monitor.tenant["development-platform-acme"].monitor_type == "CUSTOM"
      && jsondecode(aws_ce_anomaly_monitor.tenant["development-platform-acme"].monitor_specification).Tags.Key == "PlatformId"
      && jsondecode(aws_ce_anomaly_monitor.tenant["development-platform-acme"].monitor_specification).Tags.Values == ["development-platform-acme"]
    )
    error_message = "a tenant's monitor must be a custom monitor on the PlatformId tag, for that tenant's PlatformId alone"
  }

  assert {
    condition = (
      aws_ce_anomaly_subscription.tenant["development-platform-acme"].frequency == "IMMEDIATE"
      && length(aws_ce_anomaly_subscription.tenant["development-platform-acme"].subscriber) == 1
      && one(aws_ce_anomaly_subscription.tenant["development-platform-acme"].subscriber).type == "SNS"
      && one(aws_ce_anomaly_subscription.tenant["development-platform-acme"].subscriber).address == aws_sns_topic.cost_alerts.arn
    )
    error_message = "a tenant's anomalies must reach the cost-alerts topic, at IMMEDIATE frequency, the only one AWS delivers to a topic"
  }
}

run "tenant_anomaly_detection_without_tenants_is_refused" {
  command = plan

  variables {
    enable_tenant_anomaly_detection = true
  }

  expect_failures = [var.enable_tenant_anomaly_detection]
}

run "tenant_anomaly_detection_without_a_recipient_is_refused" {
  command = plan

  variables {
    budget_alert_emails             = []
    budget_alert_thresholds         = []
    enable_anomaly_detection        = false
    enable_tenant_anomaly_detection = true
    tenant_platform_ids             = ["development-platform-acme"]
  }

  expect_failures = [var.enable_tenant_anomaly_detection]
}

run "a_bare_platform_name_with_capitals_is_refused" {
  command = plan

  variables {
    tenant_platform_ids = ["Acme"]
  }

  expect_failures = [var.tenant_platform_ids]
}
