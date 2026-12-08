################################################################################
# Falco detections on a floor-tier cluster
#
# On a full-tier cluster a Grafana rule pages on a Falco detection at Critical or
# above. A floor-tier cluster evaluates no Grafana rules, so there the same
# detection pages through this alarm. The cluster's OpenTelemetry gateway writes
# Falco's falcosecurity_falco_rules_matches_total to the Platform/OTel namespace
# through its awsemf exporter, one series per rule and node, and the query sums
# every series at priority 0 (Emergency), 1 (Alert) or 2 (Critical). The
# Metrics Insights query reference lists =, != and AND as the operators WHERE
# takes, with no OR or IN, so the query excludes priorities 3 to 7 rather than
# naming 0 to 2.
#
# It pages on its own, through the critical topic, rather than through the
# critical composite. A composite notifies only when its state changes, so one
# already in ALARM for a hard-down cluster or a burning SLO, which can last
# hours, would swallow a detection.
#
# What it cannot see: awsemf sends a counter as its change since the last point
# it saw, and by default keeps a new series' first point as that baseline rather
# than sending it. Falco creates a rule's counter at its first match on a node,
# so the first detection of each rule on each node reaches neither the metric
# nor the EMF log group, whose events carry the same values
# (docs/operations.md, Falco detections).
################################################################################

locals {
  falco_query = join(" ", concat(
    [
      "SELECT SUM(falcosecurity_falco_rules_matches_total) FROM \"Platform/OTel\"",
      "WHERE ClusterName = '${var.cluster_name}'",
    ],
    [for p in ["3", "4", "5", "6", "7"] : "AND priority != '${p}'"],
  ))
}

resource "aws_cloudwatch_metric_alarm" "falco_critical_detection" {
  count = var.enable_cluster_alarms && var.observability_tier == "floor" ? 1 : 0

  alarm_name          = "${var.cluster_name}-falco-critical-detection"
  alarm_description   = "Falco detected an event at Critical, Alert or Emergency priority on ${var.cluster_name}"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  threshold           = 1

  # A cluster with no detection writes no point, so missing data is the healthy
  # case here, unlike the agent-fed alarms.
  treat_missing_data = "notBreaching"

  alarm_actions = [local.topic_arns.critical]
  ok_actions    = [local.topic_arns.info]

  metric_query {
    id          = "detections"
    expression  = local.falco_query
    period      = 60
    return_data = true
  }

  tags = local.alarm_tags.critical
}
