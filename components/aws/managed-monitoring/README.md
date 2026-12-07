# managed-monitoring

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | EKS cluster name (used for naming) | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| amg\_account\_access\_type | Whether the Grafana workspace has CURRENT\_ACCOUNT or ORGANIZATION account access | `string` | `"CURRENT_ACCOUNT"` | no |
| amg\_admin\_user\_ids | IAM Identity Center user IDs to grant Grafana ADMIN role | `list(string)` | `[]` | no |
| amg\_authentication\_providers | Grafana auth providers (AWS\_SSO, SAML) | `list(string)` | <pre>[<br/>  "AWS_SSO"<br/>]</pre> | no |
| amg\_editor\_user\_ids | IAM Identity Center user IDs to grant Grafana EDITOR role | `list(string)` | `[]` | no |
| amg\_viewer\_user\_ids | IAM Identity Center user IDs to grant Grafana VIEWER role | `list(string)` | `[]` | no |
| amp\_alert\_kms\_key\_arn | CMK encrypting the amp\_alert\_sns\_topic\_arns topics, if they carry one. The<br/>observability component encrypts its three tiers with one key, and so does<br/>shared-observability. The Alertmanager's publish role is granted<br/>kms:GenerateDataKey*/Decrypt on it, scoped by kms:ViaService to SNS.<br/><br/>Empty means the topics use SSE-SNS or no encryption. Getting this wrong fails<br/>the same silent way an absent receiver does: SNS accepts the publish and the<br/>encrypt is denied, so leave it set whenever the topics have a CMK. | `string` | `""` | no |
| amp\_alert\_rules\_enabled | Install the AMP workspace's Alertmanager definition, routing each alert to the<br/>severity topic amp\_alert\_sns\_topic\_arns names for it.<br/><br/>Off by default and refused without a destination: an Alertmanager whose route<br/>lands on a receiver with no configuration is a VALID config that silently<br/>discards every alert it accepts. It reports installed, evaluates correctly, and<br/>delivers nothing — the same looks-installed-delivers-nothing shape the alert<br/>topic policies are written to avoid.<br/><br/>This installs the routing table only. Rules that fire alerts into it are a<br/>separate concern; this component provisions no rule group. | `bool` | `false` | no |
| amp\_alert\_sns\_topic\_arns | The severity topics the AMP Alertmanager publishes to, one per tier. An alert<br/>labelled severity="warning" goes to warning and one labelled severity="info" to<br/>info. Every other alert goes to critical, an unlabelled one included, so an<br/>alert nobody classified still pages. Required when amp\_alert\_rules\_enabled is<br/>set.<br/><br/>Pass the observability component's sns\_topic\_arns output whole. It carries the<br/>three tiers in either of its modes, and writes each one's ARN to<br/>`/eks-agent-platform/<cluster>/observability/alerts_<severity>_topic_arn`. | <pre>object({<br/>    critical = string<br/>    warning  = string<br/>    info     = string<br/>  })</pre> | `null` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: the Alertmanager SNS role, the Grafana workspace role, and the two workload identities. Empty (default) = no boundary. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| amp\_query\_endpoint | AMP query endpoint (used as Grafana Prometheus data source URL) |
| amp\_remote\_write\_url | AMP remote-write endpoint (injected into the eks-gitops otel-gateway addon) |
| amp\_workspace\_arn | AMP workspace ARN |
| amp\_workspace\_id | AMP workspace ID |
| grafana\_endpoint | Grafana workspace endpoint URL |
| grafana\_token\_rotator\_role\_arn | Pod Identity role for the grafana-token-rotator CronJob. |
| grafana\_token\_secret\_name | Secrets Manager secret holding the AMG service-account token (+ the workspace/service-account ids the rotator needs). Consumed by the catalog's grafana-external-credentials ExternalSecret. |
| grafana\_url\_ssm\_parameter | SSM parameter holding the AMG workspace URL (read by cluster-bootstrap to annotate the ArgoCD cluster Secret) |
| grafana\_workspace\_arn | Grafana workspace ARN |
| grafana\_workspace\_id | Grafana workspace ID |
| monitoring\_endpoints\_secret\_name | Secrets Manager secret holding the AMP query + remote-write URLs (synced into the cluster by External Secrets Operator) |
| otel\_gateway\_amp\_role\_arn | Pod Identity role ARN bound to the otel-gateway service account (monitoring/otel-gateway) for AMP remote\_write |
<!-- END_TF_DOCS -->
