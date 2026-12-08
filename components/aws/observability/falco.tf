################################################################################
# Falco detections on a floor-tier cluster
#
# On a full-tier cluster a Grafana rule pages on a Falco detection at Critical or
# above. A floor-tier cluster evaluates no Grafana rules, so there the same
# detection pages through this file, from two signals the cluster's
# OpenTelemetry gateway writes:
#
#   - Falco's event records, in /aws/otel/<cluster>/logs. Each detection is one
#     record, so a metric filter on Falco's own container counts detections
#     exactly, whatever happens to the gateway. This is the page.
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
  floor_tier   = var.observability_tier == "floor"
  falco_alarms = var.enable_cluster_alarms && local.floor_tier

  # A record as the floor gateway writes it. Its CloudWatch Logs exporter runs
  # with raw_log off, so each record is the exporter's own JSON: Falco's event
  # (json_output) is an escaped string in body, and the pod's k8s.* attributes
  # are in resource. The pattern takes Falco's container from resource, and
  # matches body, which CloudWatch decodes first, against the priority.
  # CloudWatch's filter regex has no grouping and accepts no literal quote: \x22
  # is a quote, and | separates whole alternatives. The quote before priority
  # keeps a key that only ends in priority, such as task_priority, out.
  falco_priority_regex = join("|", [for p in ["Emergency", "Alert", "Critical"] : "\\x22priority\\x22:\\x22${p}\\x22"])
  falco_event_pattern  = "{ $.resource.['k8s.container.name'] = \"falco\" && $.body = %${local.falco_priority_regex}% }"

  falco_query = join(" ", concat(
    [
      "SELECT SUM(falcosecurity_falco_rules_matches_total) FROM \"Platform/OTel\"",
      "WHERE ClusterName = '${var.cluster_name}'",
    ],
    [for p in ["3", "4", "5", "6", "7"] : "AND priority != '${p}'"],
  ))
}

# The log group the floor gateway writes every pod's logs to. A full-tier
# gateway sends them to Loki instead, so only a floor-tier cluster has one.
# Created here, before the gateway first writes, so the metric filter below has
# a group to read and its retention is set in code: the gateway's own
# log_retention applies only to a group the exporter creates. It follows the
# tier alone, not enable_cluster_alarms, so a floor cluster keeps its retention
# with the alarms off, and turning them on never meets a group the gateway
# created. A group the gateway created first is imported, and a cluster moving
# from floor to full destroys this one, with every pod's logs it still holds
# (docs/operations.md, Falco detections).
resource "aws_cloudwatch_log_group" "otel_logs" {
  count = local.floor_tier ? 1 : 0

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
