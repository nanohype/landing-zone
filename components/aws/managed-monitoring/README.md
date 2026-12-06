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
| amp\_alert\_kms\_key\_arn | CMK encrypting amp\_alert\_sns\_topic\_arn, if it carries one. The Alertmanager's<br/>publish role is granted kms:GenerateDataKey*/Decrypt on it, scoped by<br/>kms:ViaService to SNS.<br/><br/>Empty means the topic uses SSE-SNS or no encryption. Getting this wrong fails<br/>the same silent way an absent receiver does: SNS accepts the publish and the<br/>encrypt is denied, so leave it set whenever the topic has a CMK. | `string` | `""` | no |
| amp\_alert\_rules\_enabled | Install the AMP workspace's Alertmanager definition, routing every alert to the<br/>SNS topic named by amp\_alert\_sns\_topic\_arn.<br/><br/>Off by default and refused without a destination: an Alertmanager whose route<br/>lands on a receiver with no configuration is a VALID config that silently<br/>discards every alert it accepts. It reports installed, evaluates correctly, and<br/>delivers nothing — the same looks-installed-delivers-nothing shape the alert<br/>topic policies are written to avoid.<br/><br/>This installs the routing table only. Rules that fire alerts into it are a<br/>separate concern; this component provisions no rule group. | `bool` | `false` | no |
| amp\_alert\_sns\_topic\_arn | SNS topic the AMP Alertmanager publishes to. Required when<br/>amp\_alert\_rules\_enabled is set.<br/><br/>Wire it to a severity topic the observability component publishes — it writes<br/>each tier's ARN to `/eks-agent-platform/<cluster>/observability/alerts_<severity>_topic_arn`,<br/>and exports the same set as sns\_topic\_arns. | `string` | `""` | no |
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
