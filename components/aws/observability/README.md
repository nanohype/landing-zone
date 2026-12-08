# observability

A cluster's CloudWatch alarms, the composite alarms that carry their notifications, the severity topics and the `<cluster>-overview` dashboard ([docs/operations.md, Cluster and Infrastructure Monitoring](../../../docs/operations.md#cluster-and-infrastructure-monitoring)).

On a floor-tier cluster (`observability_tier = "floor"`), where no Grafana rule is evaluated, it also pages on a Falco detection at Critical or above while `enable_cluster_alarms` is on. A metric filter on the gateway's log group, which this component creates on every floor-tier cluster, counts the event records of Falco's own container and pages the critical topic. Falco's rule-match counter in `Platform/OTel` opens a ticket as a backup, because a gateway restart re-sends its old counts ([docs/operations.md, Falco detections](../../../docs/operations.md#falco-detections)).

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | EKS cluster name (for CloudWatch metrics) | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| adopt\_topic\_arns | Central alert topic ARNs by severity (critical/warning/info), from shared-observability's sns\_topic\_arns output. Required in adopt mode; the alarms publish here instead of to local topics. | `map(string)` | `{}` | no |
| alarm\_config | Alarm thresholds configuration | <pre>object({<br/>    cpu_utilization_threshold    = number<br/>    memory_utilization_threshold = number<br/>    node_not_ready_period        = number<br/>    api_server_error_threshold   = number<br/>  })</pre> | <pre>{<br/>  "api_server_error_threshold": 5,<br/>  "cpu_utilization_threshold": 80,<br/>  "memory_utilization_threshold": 80,<br/>  "node_not_ready_period": 300<br/>}</pre> | no |
| alert\_email\_endpoints | Email addresses for SNS alerts (create mode only — in adopt mode, subscriptions belong to the central topics shared-observability owns). | `list(string)` | `[]` | no |
| enable\_cluster\_alarms | Enable EKS CloudWatch alarms | `bool` | `true` | no |
| enable\_dashboard | Enable CloudWatch dashboard | `bool` | `true` | no |
| enable\_slo\_alarms | Declare the cluster availability SLO: the burn-rate window alarms, their pair<br/>composites, and the SLO row on the dashboard.<br/><br/>Requires the enhanced Container Insights control-plane metric set, which the<br/>cluster component enables — the SLI reads apiserver\_request\_total and<br/>apiserver\_request\_total\_5xx, the same series the API-server alarm already<br/>depends on. Rides enable\_cluster\_alarms: without the per-severity composites<br/>there is nothing for a burn-rate pair to roll up into. | `bool` | `true` | no |
| observability\_mode | create — this component owns its alert delivery: it builds its own severity SNS topics,<br/>their CMK, and their policies, and points its alarms at them (the default).<br/><br/>adopt — this component participates in fleet-wide alert delivery it does not own. It builds<br/>no topics: it points the same alarms at the central topics shared-observability owns<br/>(adopt\_topic\_arns) and re-exports them through the same sns\_topic\_arns output, so a consumer<br/>wires against one interface either way. Alarm definitions stay local in both modes. | `string` | `"create"` | no |
| observability\_tier | The cluster's observability tier, the value cluster-bootstrap publishes: floor (the gateway writes metrics, logs and traces to CloudWatch and X-Ray) or full (to Amazon Managed Prometheus, Loki and Tempo instead, with Grafana). On floor, where no Grafana rule is evaluated, this component pages on a Falco detection at Critical or above while enable\_cluster\_alarms is on; on full a Grafana rule pages on it, and a second alarm would page twice. Envcommon passes the environment's value from env.hcl, the one cluster-bootstrap reads. | `string` | `"floor"` | no |
| otel\_log\_retention\_days | On a floor-tier cluster, how many days this component keeps /aws/otel/<cluster\_name>/logs, the log group the cluster's OpenTelemetry gateway writes every pod's logs to and Falco's page reads. The component creates the group before the gateway first writes. The gateway's own log\_retention, 30 in eks-gitops, applies only to a group the exporter creates itself, so keep the two equal. A full-tier cluster's gateway sends its logs to Loki, so there the component creates no group and this is not read. | `number` | `30` | no |
| paging\_endpoint\_parameter | Name of an SSM String parameter in this account holding the paging service's HTTPS integration URL. Set, the critical and warning topics subscribe it over HTTPS, so their alerts reach the on-call; info reaches no one. The URL stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt; the subscription holds the URL in state and in SNS either way. Empty subscribes nothing. Create mode only: in adopt mode the topics are shared-observability's, and the parameter is named there. | `string` | `""` | no |
| slo\_availability\_objective | Target fraction of API-server requests that are not 5xx, measured over a<br/>rolling 30 days. The error budget is 1 - this, and a burn rate of 1.0 spends<br/>that budget exactly over the window.<br/><br/>Three nines is the default because it is the standard's default objective for<br/>an availability SLI, not because it is the right number for any particular<br/>cluster: the budget it implies is about 43 minutes of full outage per 30 days.<br/>Raising it narrows the budget and makes every burn-rate alarm fire sooner. | `number` | `0.999` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| alarm\_arns | List of all child CloudWatch metric alarm ARNs (state-computers; the composites below carry the notifications) |
| alerts\_kms\_key\_arn | CMK encrypting the severity topics in create mode; empty in adopt mode, where shared-observability owns the topics and their key. A publisher that signs its own SNS calls (the AMP Alertmanager, for one) needs kms:GenerateDataKey* on this key as well as sns:Publish on the topic — without it the publish is accepted and the encrypt is denied, which surfaces nowhere. |
| composite\_alarm\_arns | Per-cluster composite alarm ARNs by severity (critical=health-critical, warning=health-degraded) — the single notification surface per severity. |
| dashboard\_url | CloudWatch dashboard URL |
| sns\_topic\_arns | Map of alert topic ARNs by severity level. In create mode these are the topics this component built; in adopt mode they are the central topics it was pointed at. Same shape either way, so a consumer wires against one interface. |
<!-- END_TF_DOCS -->
