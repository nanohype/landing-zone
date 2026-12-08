################################################################################
# Falco detections on a floor-tier cluster
#
# On a full-tier cluster a Grafana rule pages on a Falco detection at Critical or
# above. A floor-tier cluster evaluates no Grafana rules, so there the same
# detection pages through this file, from two signals the cluster's
# OpenTelemetry gateway writes:
#
#   - Falco's event records, in /aws/otel/<cluster>/logs. Each detection is one
#     record, so a metric filter counts detections exactly, whatever happens to
#     the gateway. This is the page.
#   - Falco's rule-match counter, falcosecurity_falco_rules_matches_total, which
#     the gateway's awsemf exporter writes to Platform/OTel as the change since
#     its last point, one series per rule and node. That point lives in each
#     gateway replica's memory and expires after 5 minutes, so a gateway rollout,
#     an agent reconnecting to the other replica, or a 5-minute gap re-sends a
#     series at its whole count since Falco started. Alarming on it would page
#     again for old detections, so it opens a ticket instead: a backup for a log
#     route that has stopped.
#
# Each alarm pages or tickets on its own topic rather than through a composite.
# A composite notifies only when its state changes, so one already in ALARM for a
# hard-down cluster would swallow a detection (docs/operations.md, Falco
# detections).
################################################################################

locals {
  falco_alarms = var.enable_cluster_alarms && var.observability_tier == "floor"

  # Falco writes each event as JSON with its priority by name. The gateway's
  # CloudWatch Logs exporter writes that JSON either as the record itself or as
  # a string inside its own JSON, where every quote is escaped, so the pattern
  # takes an optional backslash before each quote. CloudWatch's filter regex has
  # no grouping and accepts no literal quote or backslash: \x22 is a quote,
  # \x5C a backslash, and | separates whole alternatives.
  falco_event_pattern = format("%%%s%%", join("|", [
    for p in ["Emergency", "Alert", "Critical"] : "priority\\x5C?\\x22:\\x5C?\\x22${p}\\x5C?\\x22"
  ]))

  falco_query = join(" ", concat(
    [
      "SELECT SUM(falcosecurity_falco_rules_matches_total) FROM \"Platform/OTel\"",
      "WHERE ClusterName = '${var.cluster_name}'",
    ],
    [for p in ["3", "4", "5", "6", "7"] : "AND priority != '${p}'"],
  ))
}

# The log group the gateway writes the cluster's logs to. Created here so the
# metric filter below has one to read before the gateway first writes, and so
# its retention is set in code: the gateway's exporter should leave its own
# log_retention unset. On a full-tier cluster the gateway creates it.
resource "aws_cloudwatch_log_group" "otel_logs" {
  count = local.falco_alarms ? 1 : 0

  name              = "/aws/otel/${var.cluster_name}/logs"
  retention_in_days = var.otel_log_retention_days

  tags = local.tags
}

resource "aws_cloudwatch_log_metric_filter" "falco_critical_events" {
  count = local.falco_alarms ? 1 : 0

  name           = "${var.cluster_name}-falco-critical-events"
  log_group_name = aws_cloudwatch_log_group.otel_logs[0].name
  pattern        = local.falco_event_pattern

  metric_transformation {
    name      = "${var.cluster_name}-falco-critical-events"
    namespace = "Platform/Falco"
    value     = "1"
  }
}

# The page: one Falco event at Critical or above.
resource "aws_cloudwatch_metric_alarm" "falco_critical_event" {
  count = local.falco_alarms ? 1 : 0

  alarm_name          = "${var.cluster_name}-falco-critical-event"
  alarm_description   = "Falco recorded an event at Critical, Alert or Emergency priority on ${var.cluster_name}"
  namespace           = aws_cloudwatch_log_metric_filter.falco_critical_events[0].metric_transformation[0].namespace
  metric_name         = aws_cloudwatch_log_metric_filter.falco_critical_events[0].metric_transformation[0].name
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"

  # A cluster with no detection writes no point, so missing data is the healthy
  # case here, unlike the agent-fed alarms.
  treat_missing_data = "notBreaching"

  alarm_actions = [local.topic_arns.critical]
  ok_actions    = [local.topic_arns.info]

  tags = local.alarm_tags.critical
}

# The backup: Falco's rule-match counter at Critical or above, summed across every
# rule-and-node series with a Metrics Insights query. The Metrics Insights query
# reference lists =, != and AND as the operators WHERE takes, with no OR or IN,
# so the query excludes priorities 3 to 7 rather than naming 0 to 2. It tickets
# rather than pages, because a gateway restart re-sends old counts.
resource "aws_cloudwatch_metric_alarm" "falco_critical_count" {
  count = local.falco_alarms ? 1 : 0

  alarm_name          = "${var.cluster_name}-falco-critical-count"
  alarm_description   = "Falco's rule-match counter rose at Critical, Alert or Emergency priority on ${var.cluster_name}. A ticket: a gateway restart re-sends old counts, and the page is ${var.cluster_name}-falco-critical-event."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  threshold           = 1
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.topic_arns.warning]
  ok_actions    = [local.topic_arns.info]

  metric_query {
    id          = "detections"
    expression  = local.falco_query
    period      = 60
    return_data = true
  }

  tags = local.alarm_tags.warning
}
