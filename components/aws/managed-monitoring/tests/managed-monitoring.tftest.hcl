# Unit tests for the AMG Athena data source — the wiring that lets the finance
# board read cost out of the ACCOUNT cost pipeline's Athena workgroup.
#
# The contract under test is that the grant appears when, and only when, the
# cost-pipeline SSM subtree publishes every value it needs, and that when it does
# appear it carries the three permissions whose absence produces a silent or
# opaque failure rather than a loud one:
#
#   * PutObject on the results bucket. Athena stages every result object in the
#     workgroup's output location before Grafana reads a row, so a read-only
#     grant dies at the write with an error naming the bucket, not the missing
#     permission.
#   * kms:GenerateDataKey on the pipeline's data key. Both buckets are SSE-KMS;
#     without it the query plans, runs, and fails at the same write.
#   * ATHENA in the workspace's data_sources. The IAM can be perfect and the
#     datasource still will not exist in Grafana.
#
# Runs at command = plan against a mocked provider. The policy is jsonencode()'d
# from values resolved at plan time, so it renders for real.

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
  # The mock's random default is not a parseable ARN, and the AMP/AMG resources
  # that consume a role ARN validate it. Pin one.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock-managed-monitoring"
    }
  }
}

variables {
  cluster_name = "development-platform"
  environment  = "development"
  region       = "us-east-1"
  team         = "platform"
}

run "athena_grant_can_write_its_own_query_results" {
  command = plan

  # The published subtree, as cost-pipeline writes it.
  override_data {
    target = data.aws_ssm_parameters_by_path.cost_pipeline
    values = {
      names = [
        "/eks-agent-platform/org/cost-pipeline/athena_workgroup",
        "/eks-agent-platform/org/cost-pipeline/athena_database",
        "/eks-agent-platform/org/cost-pipeline/athena_database_arn",
        "/eks-agent-platform/org/cost-pipeline/athena_results_bucket_arn",
        "/eks-agent-platform/org/cost-pipeline/cur_bucket_arn",
        "/eks-agent-platform/org/cost-pipeline/data_kms_key_arn",
      ]
      values = [
        "org-123456789012-us-east-1-cost",
        "org_123456789012_us_west_2_cost",
        "arn:aws:glue:us-east-1:123456789012:database/org_123456789012_us_west_2_cost",
        "arn:aws:s3:::org-123456789012-us-east-1-cost-athena-123456789012",
        "arn:aws:s3:::org-123456789012-cur-export",
        "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555",
      ]
    }
  }

  assert {
    condition     = length(aws_iam_role_policy.grafana_workspace_athena) == 1
    error_message = "the cost subtree is fully published, so the Athena grant must exist"
  }

  # The write, not the read. This is the permission whose absence produces the
  # failure cost-access already documents.
  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.grafana_workspace_athena[0].policy).Statement :
      contains(s.Action, "s3:PutObject") &&
      contains(s.Resource, "arn:aws:s3:::org-123456789012-us-east-1-cost-athena-123456789012/*")
    ])
    error_message = "Athena stages results in the output bucket before any row is returned; without s3:PutObject on it every query fails at the write"
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.grafana_workspace_athena[0].policy).Statement :
      contains(s.Action, "kms:GenerateDataKey") &&
      contains(s.Resource, "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555")
    ])
    error_message = "both buckets are SSE-KMS under the pipeline's data key; without GenerateDataKey the result write is denied"
  }

  # Scoped, not "*" — this grant reaches one workgroup, not every query in the
  # account.
  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.grafana_workspace_athena[0].policy).Statement :
      contains(s.Action, "athena:StartQueryExecution") &&
      contains(s.Resource, "arn:aws:athena:us-east-1:123456789012:workgroup/org-123456789012-us-east-1-cost")
    ])
    error_message = "query execution must be scoped to the account cost workgroup"
  }

  # The IAM can be perfect and the datasource still not exist.
  assert {
    condition     = contains(aws_grafana_workspace.this.data_sources, "ATHENA")
    error_message = "ATHENA must be in the workspace data_sources or Grafana has no datasource to attach the grant to"
  }

  # And the datasource still cannot query without the values, which reach
  # eks-gitops only through this secret — a GrafanaDatasource cannot read SSM.
  assert {
    condition = alltrue([
      jsondecode(aws_secretsmanager_secret_version.monitoring_endpoints.secret_string)["ATHENA_WORKGROUP"] == "org-123456789012-us-east-1-cost",
      jsondecode(aws_secretsmanager_secret_version.monitoring_endpoints.secret_string)["ATHENA_DATABASE"] == "org_123456789012_us_west_2_cost",
      jsondecode(aws_secretsmanager_secret_version.monitoring_endpoints.secret_string)["ATHENA_RESULTS_LOCATION"] == "s3://org-123456789012-us-east-1-cost-athena-123456789012/grafana/",
    ])
    error_message = "the endpoints secret must carry the workgroup, database and results location; the datasource has no other way to reach them"
  }
}

# The half that matters for every account today: nothing has applied the cost
# pipeline, so the subtree is empty and this component must still apply.
run "no_cost_pipeline_means_no_athena_wiring_and_a_clean_apply" {
  command = plan

  override_data {
    target = data.aws_ssm_parameters_by_path.cost_pipeline
    values = {
      names  = []
      values = []
    }
  }

  assert {
    condition     = length(aws_iam_role_policy.grafana_workspace_athena) == 0
    error_message = "with no published cost subtree there is nothing to grant against; emitting a policy here would name empty ARNs that IAM accepts and then denies at query time"
  }

  assert {
    condition     = !contains(aws_grafana_workspace.this.data_sources, "ATHENA")
    error_message = "advertising an ATHENA datasource with no workgroup behind it is the dead-path shape this wiring exists to avoid"
  }

  # And the rest of the component is unaffected — this is the assertion that
  # would catch the by-path read being turned back into a by-name one, which
  # fails the whole plan when the parameter is absent.
  assert {
    condition     = contains(aws_grafana_workspace.this.data_sources, "PROMETHEUS")
    error_message = "an absent cost pipeline must not take the AMP datasource down with it"
  }

  # The keys stay present and empty rather than disappearing. The ExternalSecret
  # in eks-gitops names each one, and a key missing from the payload fails that
  # sync — which would take the AMP endpoints down with it.
  assert {
    condition = alltrue([
      jsondecode(aws_secretsmanager_secret_version.monitoring_endpoints.secret_string)["ATHENA_WORKGROUP"] == "",
      jsondecode(aws_secretsmanager_secret_version.monitoring_endpoints.secret_string)["AMP_QUERY_URL"] != "",
    ])
    error_message = "the Athena keys must stay present-and-empty when the cost pipeline is absent; dropping them fails the ExternalSecret that also carries AMP_QUERY_URL"
  }
}

# The longest role this component names is <cluster>-grafana-token-rotator; IAM
# caps a role name at 64, so cluster_name is refused at 43 characters, where it
# enters, rather than at apply.
run "cluster_name_too_long_for_the_longest_role_is_refused" {
  command = plan

  variables {
    cluster_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" # 43 chars -> -grafana-token-rotator = 65 > 64
  }

  expect_failures = [
    var.cluster_name,
  ]
}

# Every role this component creates carries the caller's permissions boundary,
# and none by default: the two it declares itself, and the two workload
# identities, read from the boundary workload-identity reports for its role. An
# unset input reaches IAM as no boundary, never as an empty string; a value that
# is not a policy ARN is refused at plan. The Alertmanager role exists only with
# alert rules enabled, which in turn needs a topic.
run "roles_carry_no_boundary_by_default" {
  command = plan

  variables {
    amp_alert_rules_enabled = true
    amp_alert_sns_topic_arns = {
      critical = "arn:aws:sns:us-east-1:123456789012:alerts-critical"
      warning  = "arn:aws:sns:us-east-1:123456789012:alerts-warning"
      info     = "arn:aws:sns:us-east-1:123456789012:alerts-info"
    }
  }

  assert {
    condition     = module.otel_gateway_amp.permissions_boundary == null && module.grafana_token_rotator_irsa.permissions_boundary == null
    error_message = "with permissions_boundary_arn unset, the OTel gateway's and the Grafana token rotator's workload identities must carry no boundary"
  }

  assert {
    condition     = aws_iam_role.grafana_workspace.permissions_boundary == null && aws_iam_role.amp_alertmanager_sns[0].permissions_boundary == null
    error_message = "with permissions_boundary_arn unset, the Grafana and Alertmanager roles must carry no boundary"
  }
}

run "roles_carry_the_boundary_they_are_given" {
  command = plan

  variables {
    amp_alert_rules_enabled = true
    amp_alert_sns_topic_arns = {
      critical = "arn:aws:sns:us-east-1:123456789012:alerts-critical"
      warning  = "arn:aws:sns:us-east-1:123456789012:alerts-warning"
      info     = "arn:aws:sns:us-east-1:123456789012:alerts-info"
    }
    permissions_boundary_arn = "arn:aws:iam::123456789012:policy/platform-boundary"
  }

  assert {
    condition     = aws_iam_role.grafana_workspace.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-boundary"
    error_message = "the Grafana workspace role must carry the permissions boundary it is given"
  }

  assert {
    condition     = aws_iam_role.amp_alertmanager_sns[0].permissions_boundary == "arn:aws:iam::123456789012:policy/platform-boundary"
    error_message = "the Alertmanager SNS role must carry the permissions boundary it is given"
  }

  assert {
    condition     = module.otel_gateway_amp.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-boundary" && module.grafana_token_rotator_irsa.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-boundary"
    error_message = "the OTel gateway's and the Grafana token rotator's workload identities must carry the permissions boundary they are given"
  }
}

run "a_boundary_that_is_not_a_policy_arn_is_refused" {
  command = plan

  variables {
    permissions_boundary_arn = "platform-boundary"
  }

  expect_failures = [var.permissions_boundary_arn]
}

# The Alertmanager sends each alert to the topic its severity label names, and
# everything else to critical. The routing table is decoded from the rendered
# definition, both YAML levels, so the assertions read what AMP will load.
run "each_alert_goes_to_the_topic_its_severity_names" {
  command = plan

  variables {
    amp_alert_rules_enabled = true
    amp_alert_sns_topic_arns = {
      critical = "arn:aws:sns:us-east-1:123456789012:alerts-critical"
      warning  = "arn:aws:sns:us-east-1:123456789012:alerts-warning"
      info     = "arn:aws:sns:us-east-1:123456789012:alerts-info"
    }
    amp_alert_kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/alerts"
  }

  assert {
    condition     = yamldecode(yamldecode(aws_prometheus_alert_manager_definition.this[0].definition).alertmanager_config).route.receiver == "critical"
    error_message = "the root route must land on critical, so an alert labelled neither warning nor info, or not labelled at all, still pages"
  }

  assert {
    condition = [
      for r in yamldecode(yamldecode(aws_prometheus_alert_manager_definition.this[0].definition).alertmanager_config).route.routes :
      { receiver = r.receiver, matchers = r.matchers }
      ] == [
      { receiver = "warning", matchers = ["severity=\"warning\""] },
      { receiver = "info", matchers = ["severity=\"info\""] },
    ]
    error_message = "the child routes must send severity=warning to warning and severity=info to info, and nothing else"
  }

  assert {
    condition = {
      for r in yamldecode(yamldecode(aws_prometheus_alert_manager_definition.this[0].definition).alertmanager_config).receivers :
      r.name => [for c in r.sns_configs : c.topic_arn]
      } == {
      critical = ["arn:aws:sns:us-east-1:123456789012:alerts-critical"]
      warning  = ["arn:aws:sns:us-east-1:123456789012:alerts-warning"]
      info     = ["arn:aws:sns:us-east-1:123456789012:alerts-info"]
    }
    error_message = "each severity's receiver must publish to that severity's topic, and only to it"
  }

  assert {
    condition = alltrue([
      for r in yamldecode(yamldecode(aws_prometheus_alert_manager_definition.this[0].definition).alertmanager_config).receivers :
      alltrue([for c in r.sns_configs : c.sigv4 == { region = "us-east-1", role_arn = aws_iam_role.amp_alertmanager_sns[0].arn }])
    ])
    error_message = "every receiver must sign its publish as the Alertmanager role, in the workspace's region"
  }

  assert {
    condition = toset(one([
      for s in jsondecode(aws_iam_role_policy.amp_alertmanager_sns[0].policy).Statement : s.Resource if s.Sid == "PublishAlerts"
      ])) == toset([
      "arn:aws:sns:us-east-1:123456789012:alerts-critical",
      "arn:aws:sns:us-east-1:123456789012:alerts-warning",
      "arn:aws:sns:us-east-1:123456789012:alerts-info",
    ])
    error_message = "the publish role must reach each severity topic, and no other"
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.amp_alertmanager_sns[0].policy).Statement : s.Resource if s.Sid == "EncryptAlerts"
    ]) == "arn:aws:kms:us-east-1:123456789012:key/alerts"
    error_message = "the publish role must be able to encrypt with the topics' key, or SNS accepts the publish and drops it"
  }
}

run "alert_rules_without_topics_are_refused" {
  command = plan

  variables {
    amp_alert_rules_enabled = true
  }

  expect_failures = [var.amp_alert_sns_topic_arns]
}

run "a_severity_topic_that_is_not_an_sns_arn_is_refused" {
  command = plan

  variables {
    amp_alert_rules_enabled = true
    amp_alert_sns_topic_arns = {
      critical = "arn:aws:sns:us-east-1:123456789012:alerts-critical"
      warning  = "alerts-warning"
      info     = "arn:aws:sns:us-east-1:123456789012:alerts-info"
    }
  }

  expect_failures = [var.amp_alert_sns_topic_arns]
}
