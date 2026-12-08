data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  # Key on the full cluster name (<environment>-<clusterName>) so the addon roles match
  # this cluster's AMP/AMG resources (which already key on var.cluster_name) and don't
  # collide with a co-located sibling cluster in the same account and environment.
  role_name_prefix = var.cluster_name

  # The boundary every role here carries. Empty means none, which IAM must
  # receive as null rather than as an empty string.
  permissions_boundary = var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null

  tags = merge(var.tags, {
    Component = "managed-monitoring"
    Team      = var.team
  })
}

################################################################################
# Amazon Managed Service for Prometheus (AMP) workspace
################################################################################

resource "aws_prometheus_workspace" "this" {
  alias = "${var.cluster_name}-amp"

  tags = local.tags
}

# Every receiver carries a real destination or this resource does not exist.
#
# A receiver declared with a name and no configuration — `- name: default` and
# nothing else — is a valid Alertmanager config that accepts every alert routed to
# it and drops it. Nothing errors: the workspace reports the definition installed,
# the route matches, and the alert is discarded. That is indistinguishable from a
# quiet cluster, which is the worst way for an alerting path to be wrong.
#
# The topics are therefore a required input whenever the flag is set (validated on
# the variable). They are not defaulted, because a default topic ARN would be an
# estate value and a wrong one fails the same silent way an absent one does.
resource "aws_iam_role" "amp_alertmanager_sns" {
  count = var.amp_alert_rules_enabled ? 1 : 0

  name                 = "${local.role_name_prefix}-amp-alertmanager-sns"
  permissions_boundary = local.permissions_boundary

  # AMP publishes to SNS by assuming a role in this account rather than acting as a
  # service principal, so the topic's own policy cannot admit it the way it admits
  # cloudwatch.amazonaws.com. The role is minted here because the publisher owns
  # its own identity, and requiring the caller to supply one would put a second
  # estate ARN in every leaf that turns alerting on.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "aps.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
        ArnEquals    = { "aws:SourceArn" = aws_prometheus_workspace.this.arn }
      }
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "amp_alertmanager_sns" {
  count = var.amp_alert_rules_enabled ? 1 : 0

  name = "publish"
  role = aws_iam_role.amp_alertmanager_sns[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Sid      = "PublishAlerts"
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = distinct([for severity in local.amp_alert_severities : var.amp_alert_sns_topic_arns[severity]])
      }],
      # Only when the topic carries a CMK. SNS calls KMS as the publishing
      # principal, so without this the publish is accepted and the encrypt is
      # denied — a drop with no error at the Alertmanager.
      var.amp_alert_kms_key_arn == "" ? [] : [{
        Sid    = "EncryptAlerts"
        Effect = "Allow"
        Action = [
          "kms:GenerateDataKey*",
          "kms:Decrypt",
        ]
        Resource = var.amp_alert_kms_key_arn
        Condition = {
          StringEquals = {
            "kms:ViaService" = "sns.${var.region}.amazonaws.com"
          }
        }
      }],
    )
  })
}

locals {
  # One receiver per severity tier, each publishing to that tier's topic.
  amp_alert_severities = ["critical", "warning", "info"]
}

# Each alert goes to the topic its severity label names. The root route's receiver
# is critical, so an alert labelled neither warning nor info pages, an unlabelled
# one included: a rule that forgot its label is still heard.
#
# AMP takes the routing table as a string under alertmanager_config, in standalone
# Alertmanager's format, and rejects one it cannot load: the definition goes to
# CREATION_FAILED or UPDATE_FAILED, and the apply fails with AMP's reason. Both
# levels are rendered with yamlencode, so the table is data, not indentation.
resource "aws_prometheus_alert_manager_definition" "this" {
  count        = var.amp_alert_rules_enabled ? 1 : 0
  workspace_id = aws_prometheus_workspace.this.id

  definition = yamlencode({
    alertmanager_config = yamlencode({
      route = {
        receiver = "critical"
        group_by = ["alertname", "cluster"]
        routes = [
          for severity in ["warning", "info"] : {
            receiver = severity
            matchers = ["severity=\"${severity}\""]
          }
        ]
      }
      receivers = [
        for severity in local.amp_alert_severities : {
          name = severity
          sns_configs = [{
            topic_arn = var.amp_alert_sns_topic_arns[severity]
            sigv4 = {
              region   = var.region
              role_arn = aws_iam_role.amp_alertmanager_sns[0].arn
            }
          }]
        }
      ]
    })
  })
}

################################################################################
# Pod Identity — OpenTelemetry Collector gateway remote-write into AMP
#
# Grants the in-cluster OpenTelemetry Collector gateway (Deployment, service
# account `otel-gateway` in the `monitoring` namespace) aps:RemoteWrite on this
# workspace via EKS Pod Identity. The gateway is the single egress that signs AMP
# remote-writes with SigV4; the credential chain resolves through the Pod Identity
# agent, with no role-arn annotation on the pod. Without the binding the pod falls
# back to the node instance role, which has no aps:RemoteWrite and gets a 403 on
# every remote_write batch.
################################################################################

module "otel_gateway_amp" {
  source = "../../../modules/aws/workload-identity"

  role_name            = "${local.role_name_prefix}-otel-gateway-amp"
  cluster_name         = var.cluster_name
  namespace            = "monitoring"
  service_account      = "otel-gateway"
  permissions_boundary = local.permissions_boundary

  policy_statements = [
    {
      Effect = "Allow"
      Action = [
        "aps:RemoteWrite",
        "aps:GetSeries",
        "aps:GetLabels",
        "aps:GetMetricMetadata",
      ]
      Resource = [aws_prometheus_workspace.this.arn]
    },
  ]

  tags = local.tags
}

################################################################################
# Amazon Managed Grafana (AMG) workspace
################################################################################

resource "aws_iam_role" "grafana_workspace" {
  name                 = "${var.cluster_name}-amg-service-role"
  permissions_boundary = local.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "grafana.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "grafana_workspace_amp" {
  name = "amp-data-source"
  role = aws_iam_role.grafana_workspace.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "aps:ListWorkspaces",
        "aps:DescribeWorkspace",
        "aps:QueryMetrics",
        "aps:GetLabels",
        "aps:GetSeries",
        "aps:GetMetricMetadata",
      ]
      Resource = "*"
    }]
  })
}

resource "aws_iam_role_policy" "grafana_workspace_cloudwatch" {
  name = "cloudwatch-data-source"
  role = aws_iam_role.grafana_workspace.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "cloudwatch:DescribeAlarmsForMetric",
        "cloudwatch:DescribeAlarmHistory",
        "cloudwatch:DescribeAlarms",
        "cloudwatch:ListMetrics",
        "cloudwatch:GetMetricStatistics",
        "cloudwatch:GetMetricData",
        "cloudwatch:GetInsightRuleReport",
        "logs:DescribeLogGroups",
        "logs:GetLogGroupFields",
        "logs:StartQuery",
        "logs:StopQuery",
        "logs:GetQueryResults",
        "logs:GetLogEvents",
        "ec2:DescribeTags",
        "ec2:DescribeInstances",
        "ec2:DescribeRegions",
      ]
      Resource = "*"
    }]
  })
}

# ── Athena / CUR data source ────────────────────────────────────────────────
#
# The finance board reads cost out of the ACCOUNT cost pipeline's Athena
# workgroup, not a per-cluster one: one place the number comes from, N Grafana
# workspaces reading it.
#
# Read by PATH, not by name, and that is the whole design. A
# `data "aws_ssm_parameter"` for a name that does not exist fails the plan, so a
# hard read here would make managed-monitoring unappliable on any account where
# the cost pipeline has not been applied — which is every account today.
# `get_parameters_by_path` on an absent subtree answers with an empty set and
# exit 0 (verified against the live account), so the presence of the substrate
# decides whether the datasource exists. No knob, no ARN-list input, and nothing
# to keep in sync: wiring appears when the pipeline it reads does.
data "aws_ssm_parameters_by_path" "cost_pipeline" {
  path            = "/eks-agent-platform/org/cost-pipeline"
  with_decryption = true
}

locals {
  # Map the flat name/value pair lists back into something addressable.
  cost_params = zipmap(
    [for n in data.aws_ssm_parameters_by_path.cost_pipeline.names : basename(n)],
    data.aws_ssm_parameters_by_path.cost_pipeline.values,
  )

  # Every value the grant needs, or none of them. A partially-published subtree
  # is not a half-working datasource — it is a policy naming an empty ARN, which
  # IAM accepts and which then denies at query time with nothing to read.
  # The ARN is what the IAM grant scopes to; the NAME is what the Grafana
  # datasource queries. Both are required, because a readiness check covering
  # only one lets the other be empty — and an Athena datasource pointed at an
  # empty database name is a panel that renders an error, not a panel that is
  # absent.
  cost_required = ["athena_workgroup", "athena_database", "athena_database_arn", "athena_results_bucket_arn", "cur_bucket_arn", "data_kms_key_arn"]
  cost_ready    = length([for k in local.cost_required : k if try(local.cost_params[k], "") != ""]) == length(local.cost_required)

  athena_data_source = local.cost_ready ? ["ATHENA"] : []
}

resource "aws_iam_role_policy" "grafana_workspace_athena" {
  count = local.cost_ready ? 1 : 0

  name = "athena-data-source"
  role = aws_iam_role.grafana_workspace.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Scoped to the one workgroup the account's cost pipeline owns. Grafana
        # lists workgroups to populate its datasource picker, which needs the
        # unscoped List; everything that reads or runs is bound to this one.
        Sid    = "RunCostQueries"
        Effect = "Allow"
        Action = [
          "athena:StartQueryExecution",
          "athena:StopQueryExecution",
          "athena:GetQueryExecution",
          "athena:GetQueryResults",
          "athena:GetQueryResultsStream",
          "athena:GetWorkGroup",
          "athena:GetDataCatalog",
          "athena:GetDatabase",
          "athena:GetTableMetadata",
          "athena:ListDatabases",
          "athena:ListTableMetadata",
        ]
        Resource = [
          "arn:${data.aws_partition.current.partition}:athena:${var.region}:${data.aws_caller_identity.current.account_id}:workgroup/${local.cost_params["athena_workgroup"]}",
          "arn:${data.aws_partition.current.partition}:athena:${var.region}:${data.aws_caller_identity.current.account_id}:datacatalog/AwsDataCatalog",
        ]
      },
      {
        Sid      = "ListWorkgroupsForThePicker"
        Effect   = "Allow"
        Action   = ["athena:ListWorkGroups", "athena:ListDataCatalogs"]
        Resource = "*"
      },
      {
        # Glue holds the table metadata Athena plans against. Scoped to the
        # cost database and its tables — the catalog grant is unavoidable
        # because Glue models the account catalog as its own resource.
        Sid    = "ReadCostTableMetadata"
        Effect = "Allow"
        Action = [
          "glue:GetDatabase",
          "glue:GetDatabases",
          "glue:GetTable",
          "glue:GetTables",
          "glue:GetPartition",
          "glue:GetPartitions",
        ]
        Resource = [
          "arn:${data.aws_partition.current.partition}:glue:${var.region}:${data.aws_caller_identity.current.account_id}:catalog",
          local.cost_params["athena_database_arn"],
          "${replace(local.cost_params["athena_database_arn"], ":database/", ":table/")}/*",
        ]
      },
      {
        # Read the CUR Parquet, and read AND WRITE the results bucket. The write
        # is not optional and is the step people forget: Athena stages every
        # result object in the workgroup's output location before Grafana can
        # read a single row, so a read-only grant fails at the write with an
        # error naming the bucket rather than the missing permission.
        Sid    = "ReadCurWriteResults"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket",
          "s3:GetBucketLocation",
        ]
        Resource = [
          local.cost_params["cur_bucket_arn"],
          "${local.cost_params["cur_bucket_arn"]}/*",
          local.cost_params["athena_results_bucket_arn"],
          "${local.cost_params["athena_results_bucket_arn"]}/*",
        ]
      },
      {
        Sid      = "WriteQueryResults"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = ["${local.cost_params["athena_results_bucket_arn"]}/*"]
      },
      {
        # Both buckets are SSE-KMS under the pipeline's data key. Without this
        # the failure is the one cost-access already documents: the query plans,
        # runs, and dies at the result write with an opaque AccessDenied.
        Sid    = "UseThePipelineDataKey"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey",
        ]
        Resource = [local.cost_params["data_kms_key_arn"]]
      },
    ]
  })
}

resource "aws_grafana_workspace" "this" {
  name                     = "${var.cluster_name}-amg"
  account_access_type      = var.amg_account_access_type
  authentication_providers = var.amg_authentication_providers
  permission_type          = "SERVICE_MANAGED"
  role_arn                 = aws_iam_role.grafana_workspace.arn

  data_sources = concat(["PROMETHEUS", "CLOUDWATCH"], local.athena_data_source)

  tags = local.tags
}

################################################################################
# AMG role assignments — humans
################################################################################

resource "aws_grafana_role_association" "admin" {
  count = length(var.amg_admin_user_ids) > 0 ? 1 : 0

  role         = "ADMIN"
  user_ids     = var.amg_admin_user_ids
  workspace_id = aws_grafana_workspace.this.id
}

resource "aws_grafana_role_association" "editor" {
  count = length(var.amg_editor_user_ids) > 0 ? 1 : 0

  role         = "EDITOR"
  user_ids     = var.amg_editor_user_ids
  workspace_id = aws_grafana_workspace.this.id
}

resource "aws_grafana_role_association" "viewer" {
  count = length(var.amg_viewer_user_ids) > 0 ? 1 : 0

  role         = "VIEWER"
  user_ids     = var.amg_viewer_user_ids
  workspace_id = aws_grafana_workspace.this.id
}

################################################################################
# Endpoint wiring — make the per-environment AMP/AMG endpoints available to the
# in-cluster consumers without hand-edited placeholders.
#
#   - AMP query + remote-write URLs go to Secrets Manager. External Secrets
#     Operator syncs them into the cluster (the aws-secrets-manager
#     ClusterSecretStore), where the Grafana data source templates its url from
#     the synced Secret and the OTel gateway reads its remote-write url from an env
#     var. The endpoints aren't sensitive; Secrets Manager is simply the store
#     ESO is wired to, alongside the Grafana service-account token.
#   - The AMG workspace URL goes to SSM. The Grafana CR's url field can't be
#     templated from a Secret, so cluster-bootstrap reads it from here and stamps
#     it onto the ArgoCD cluster Secret, where the dashboards ApplicationSet
#     injects it into the Grafana CR via the cluster generator.
################################################################################

resource "aws_secretsmanager_secret" "monitoring_endpoints" {
  # Cluster-scoped so co-located sibling clusters in one account+region don't
  # collide on the Secrets Manager name. The eks-gitops ExternalSecret readers
  # patch remoteRef.key to this same <cluster_name>-… per cluster.
  name = "${var.cluster_name}-managed-monitoring-endpoints"
  # Endpoints, not credentials — drop the recovery window so a teardown/recreate
  # cycle doesn't collide with a soft-deleted secret of the same name.
  recovery_window_in_days = 0

  tags = local.tags
}

resource "aws_secretsmanager_secret_version" "monitoring_endpoints" {
  secret_id = aws_secretsmanager_secret.monitoring_endpoints.id
  # The Athena keys ride the same secret the AMP endpoints do, because they
  # answer the same question for the same consumer: a GrafanaDatasource in
  # eks-gitops cannot read SSM, so every account-specific value it needs arrives
  # through this secret and the ExternalSecret that syncs it.
  #
  # Empty strings rather than omitted keys when the cost pipeline is absent. The
  # ExternalSecret names each key explicitly and fails to sync a key that is not
  # in the payload, which would take the AMP endpoints down with it — so the
  # shape stays constant and the Athena datasource simply has nothing to point
  # at, which is the state it is already gated on.
  secret_string = jsonencode({
    AMP_QUERY_URL           = aws_prometheus_workspace.this.prometheus_endpoint
    AMP_REMOTE_WRITE_URL    = "${aws_prometheus_workspace.this.prometheus_endpoint}api/v1/remote_write"
    ATHENA_WORKGROUP        = try(local.cost_params["athena_workgroup"], "")
    ATHENA_DATABASE         = try(local.cost_params["athena_database"], "")
    ATHENA_RESULTS_LOCATION = local.cost_ready ? "s3://${replace(local.cost_params["athena_results_bucket_arn"], "arn:${data.aws_partition.current.partition}:s3:::", "")}/grafana/" : ""
  })
}

resource "aws_ssm_parameter" "grafana_url" {
  name  = "/eks-agent-platform/${var.cluster_name}/managed-monitoring/grafana_url"
  type  = "String"
  value = "https://${aws_grafana_workspace.this.endpoint}"

  tags = local.tags
}

# AMP (Amazon Managed Prometheus) query endpoint — consumed by opencost via a
# sigv4 proxy (cluster-bootstrap stamps it onto the cluster Secret annotation
# monitoring/amp-endpoint, the opencost ApplicationSet reads it). Same
# publish-to-SSM pattern as grafana_url so the value never lands in gitops.
resource "aws_ssm_parameter" "amp_endpoint" {
  name  = "/eks-agent-platform/${var.cluster_name}/managed-monitoring/amp_endpoint"
  type  = "String"
  value = aws_prometheus_workspace.this.prometheus_endpoint

  tags = local.tags
}

# AMP workspace id — the opencost chart's native AMP integration keys on the
# workspace id (opencost.prometheus.amp.workspaceId), not the full URL.
resource "aws_ssm_parameter" "amp_workspace_id" {
  name  = "/eks-agent-platform/${var.cluster_name}/managed-monitoring/amp_workspace_id"
  type  = "String"
  value = aws_prometheus_workspace.this.id

  tags = local.tags
}

################################################################################
# The Grafana service account, its token, and the rotation that keeps it alive
#
# grafana-operator pushes every dashboard, data source and alert rule into the
# AMG workspace using a bearer token it reads from a Secret. The catalog's
# ExternalSecret sources that token from a Secrets Manager secret named
# `<cluster_name>-grafana-token` (cluster-scoped), and nothing else creates it —
# so terraform seeds it here. Without the seed, day 0 needs a human in the loop
# and the dashboards app ships broken on every fresh install.
#
# There is no long-lived credential to reach for. AMG caps a service-account
# token at 30 days (CreateWorkspaceServiceAccountToken rejects secondsToLive >
# 2592000), and grafana-operator's `external` Grafana CR speaks only a bearer
# apiKey — it has no SigV4/IAM path. So the token MUST be rotated by something,
# and a hand-made one is a 30-day fuse under every cluster we vend.
#
# Two halves, and both are needed:
#
#   - Terraform seeds the first token here, so day 0 is green with no manual
#     step. It seeds once: the version's ignore_changes below keeps every later
#     apply from writing the bootstrap token back over the rotator's.
#   - The grafana-token-rotator CronJob in the gitops catalog replaces it weekly
#     thereafter, using the Pod Identity granted below. It mints from the
#     workspace and service account the secret names, not from the old token,
#     so its next run is also what recovers a cluster that sat stopped longer
#     than the token's life.
#
# The secret carries its own config (workspaceId, serviceAccountId, region)
# alongside the token. That is what lets the rotator run with no ApplicationSet
# templating and no new cluster-Secret annotations — it reads everything it
# needs from the one secret it is already required to read.
################################################################################

# ADMIN, not EDITOR: grafana-operator reconciles GrafanaDatasource and
# GrafanaAlertRuleGroup CRs, and Grafana gates data-source and alerting
# provisioning behind admin. The scope is the workspace, nothing else.
resource "aws_grafana_workspace_service_account" "dashboards" {
  name         = "grafana-operator"
  grafana_role = "ADMIN"
  workspace_id = aws_grafana_workspace.this.id
}

resource "aws_grafana_workspace_service_account_token" "bootstrap" {
  name               = "terraform-bootstrap"
  service_account_id = aws_grafana_workspace_service_account.dashboards.service_account_id
  seconds_to_live    = 2592000 # 30 days — the AMG maximum
  workspace_id       = aws_grafana_workspace.this.id
}

resource "aws_secretsmanager_secret" "grafana_token" {
  # Cluster-scoped (see monitoring_endpoints above) — the dashboards ExternalSecret
  # + rotator CronJob patch this same <cluster_name>-grafana-token per cluster.
  name = "${var.cluster_name}-grafana-token"
  # The rotator replaces this value in place. Drop the recovery window so a
  # teardown/recreate cycle doesn't collide with a soft-deleted secret of the
  # same name — same reasoning as monitoring_endpoints above.
  recovery_window_in_days = 0

  tags = local.tags
}

resource "aws_secretsmanager_secret_version" "grafana_token" {
  secret_id = aws_secretsmanager_secret.grafana_token.id
  secret_string = jsonencode({
    token            = aws_grafana_workspace_service_account_token.bootstrap.key
    workspaceId      = aws_grafana_workspace.this.id
    serviceAccountId = aws_grafana_workspace_service_account.dashboards.service_account_id
    region           = var.region
  })

  # The CronJob owns this value once it has run. Without ignore_changes, every
  # subsequent apply would stomp the live token back to the bootstrap one in
  # Terraform's state — which, more than 30 days after the install, has expired.
  # The apply would report success and the dashboards would go dark.
  lifecycle {
    ignore_changes = [secret_string]
  }
}

# The rotator needs exactly three things: mint a token, list and delete the old
# ones (AMG caps tokens per service account, so they must not accumulate), and
# write the result back to the single secret it owns.
module "grafana_token_rotator_irsa" {
  source = "../../../modules/aws/workload-identity"

  role_name            = "${local.role_name_prefix}-grafana-token-rotator"
  cluster_name         = var.cluster_name
  namespace            = "grafana-operator"
  service_account      = "grafana-token-rotator"
  permissions_boundary = local.permissions_boundary

  policy_statements = [
    {
      Effect = "Allow"
      Action = [
        "grafana:CreateWorkspaceServiceAccountToken",
        "grafana:ListWorkspaceServiceAccountTokens",
        "grafana:DeleteWorkspaceServiceAccountToken",
      ]
      Resource = [aws_grafana_workspace.this.arn]
    },
    {
      Effect = "Allow"
      Action = [
        "secretsmanager:PutSecretValue",
        "secretsmanager:DescribeSecret",
      ]
      Resource = [aws_secretsmanager_secret.grafana_token.arn]
    },
  ]

  tags = local.tags
}
