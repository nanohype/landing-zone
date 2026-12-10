data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id

  tags = merge(var.tags, {
    Component = "cost"
    Team      = var.team
  })
}

# The account's alert email, from the parameter this account holds
# (docs/operations.md, Alert recipients). AWS Budgets and Cost Anomaly
# Detection email it directly, and the cost-alerts topic subscribes it.
module "alert_recipients" {
  source = "../../../modules/aws/alert-recipients"

  alert_email_parameter = var.alert_email_parameter
  emailed_topic_arns    = { cost_alerts = aws_sns_topic.cost_alerts.arn }
}

locals {
  # Every budget recipient: the leaf's literal addresses, then the account's
  # parameter.
  alert_emails = concat(var.budget_alert_emails, module.alert_recipients.alert_emails)
}

################################################################################
# AWS Budget
################################################################################

resource "aws_budgets_budget" "monthly" {
  name         = "${var.environment}-monthly-budget"
  budget_type  = "COST"
  limit_amount = var.monthly_budget_limit
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name = "TagKeyValue"
    # AWS separates the tag key from its value with a literal "$", so the filter
    # needs one dollar that reaches AWS and one interpolation that resolves
    # first. Written as a template the two collide: doubling the dollar is HCL's
    # escape for a literal opening brace, the whole expression becomes text, and
    # the filter matches a tag value no resource carries. format() keeps them
    # apart — the verb resolves, the separator does not.
    #
    # The filter matches only once Environment is an active cost allocation tag,
    # which org-cost's cost_allocation_tag_keys sets in the management account,
    # from the owner's management repository, or which an account in no
    # organization activates once in its own Billing console (org-cost's README).
    # Until then the budget sees $0 and never alerts.
    values = [format("user:Environment$%s", var.environment)]
  }

  dynamic "notification" {
    for_each = var.budget_alert_thresholds
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = notification.value >= 100 ? "ACTUAL" : "FORECASTED"
      subscriber_email_addresses = local.alert_emails
    }
  }
}

################################################################################
# Cost Anomaly Detection
################################################################################

resource "aws_ce_anomaly_monitor" "this" {
  count = var.enable_anomaly_detection ? 1 : 0

  name              = "${var.environment}-cost-anomaly-monitor"
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE"
}

resource "aws_ce_anomaly_subscription" "this" {
  count = var.enable_anomaly_detection ? 1 : 0

  name = "${var.environment}-cost-anomaly-alerts"

  monitor_arn_list = [aws_ce_anomaly_monitor.this[0].arn]

  frequency = "DAILY"

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.anomaly_threshold)]
    }
  }

  dynamic "subscriber" {
    for_each = var.budget_alert_emails
    content {
      type    = "EMAIL"
      address = subscriber.value
    }
  }

  # The account's parameter, keyed by the input rather than by the address, which
  # is sensitive.
  dynamic "subscriber" {
    for_each = var.alert_email_parameter != "" ? ["alert_email_parameter"] : []
    content {
      type    = "EMAIL"
      address = module.alert_recipients.alert_emails[0]
    }
  }
}

################################################################################
# Cost Alerts SNS Topic — SSE-KMS
#
# AWS Cost Anomaly Detection publishes to this topic; SSE-SNS makes SNS call
# kms:GenerateDataKey*/Decrypt as the costalerts service principal, so the key
# policy admits it (scoped to this account).
################################################################################

resource "aws_kms_key" "cost_alerts" {
  description             = "${var.environment} cost alerts topic encryption key"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableRootAccount"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowCostAnomalyPublish"
        Effect    = "Allow"
        Principal = { Service = "costalerts.amazonaws.com" }
        Action = [
          "kms:GenerateDataKey*",
          "kms:Decrypt",
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = local.account_id
          }
        }
      },
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "cost_alerts" {
  name          = "alias/${var.environment}-cost-alerts"
  target_key_id = aws_kms_key.cost_alerts.key_id
}

resource "aws_sns_topic" "cost_alerts" {
  name              = "${var.environment}-cost-alerts"
  kms_master_key_id = aws_kms_key.cost_alerts.arn

  tags = local.tags
}

# Cost Anomaly Detection publishes only to a topic whose access policy names
# costalerts.amazonaws.com, and a topic's default policy does not. Scoped to
# this account, as AWS documents for that principal and as the key policy
# above is.
resource "aws_sns_topic_policy" "cost_alerts" {
  arn = aws_sns_topic.cost_alerts.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowCostAnomalyPublish"
        Effect    = "Allow"
        Principal = { Service = "costalerts.amazonaws.com" }
        Action    = "SNS:Publish"
        Resource  = aws_sns_topic.cost_alerts.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
        }
      },
    ]
  })
}

resource "aws_sns_topic_subscription" "cost_alert_email" {
  for_each = toset(var.budget_alert_emails)

  topic_arn = aws_sns_topic.cost_alerts.arn
  protocol  = "email"
  endpoint  = each.value
}

################################################################################
# SSM Parameters
################################################################################

resource "aws_ssm_parameter" "budget_name" {
  name  = "/platform/${var.environment}/cost/budget-name"
  type  = "String"
  value = aws_budgets_budget.monthly.name
  tags  = local.tags
}

resource "aws_ssm_parameter" "budget_limit" {
  name  = "/platform/${var.environment}/cost/budget-limit"
  type  = "String"
  value = tostring(var.monthly_budget_limit)
  tags  = local.tags
}

resource "aws_ssm_parameter" "anomaly_monitor_arn" {
  count = var.enable_anomaly_detection ? 1 : 0

  name  = "/platform/${var.environment}/cost/anomaly-monitor-arn"
  type  = "String"
  value = aws_ce_anomaly_monitor.this[0].arn
  tags  = local.tags
}

################################################################################
# Per-Tenant Cost Anomaly Detection
#
# One custom monitor per tenant, on its PlatformId cost allocation tag: the tag
# tenant-substrate puts on every datastore a tenant runs, valued
# <cluster_name>-<platform>, which the operator's budgets query too. The account
# monitor above watches AWS services, a kind of monitor an account may hold only
# one of and that no filter limits to a tenant.
#
# Alerts go to the cost-alerts topic, which admits Cost Anomaly Detection (its
# topic policy above) and emails the account's alert address. AWS delivers to a
# topic only at IMMEDIATE frequency; DAILY and WEEKLY email a digest instead.
################################################################################

resource "aws_ce_anomaly_monitor" "tenant" {
  for_each = var.enable_tenant_anomaly_detection ? var.tenant_platform_ids : toset([])

  name         = "${var.environment}-tenant-${each.key}-anomaly"
  monitor_type = "CUSTOM"
  monitor_specification = jsonencode({
    And            = null
    CostCategories = null
    Dimensions     = null
    Not            = null
    Or             = null
    Tags = {
      Key          = "PlatformId"
      MatchOptions = null
      Values       = [each.key]
    }
  })

  tags = merge(local.tags, {
    PlatformId = each.key
  })
}

resource "aws_ce_anomaly_subscription" "tenant" {
  for_each = var.enable_tenant_anomaly_detection ? var.tenant_platform_ids : toset([])

  name = "${var.environment}-tenant-${each.key}-anomaly-sub"

  monitor_arn_list = [aws_ce_anomaly_monitor.tenant[each.key].arn]

  frequency = "IMMEDIATE"

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.tenant_anomaly_threshold)]
    }
  }

  subscriber {
    type    = "SNS"
    address = aws_sns_topic.cost_alerts.arn
  }

  depends_on = [aws_sns_topic_policy.cost_alerts]
}
