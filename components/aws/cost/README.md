# cost

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| monthly\_budget\_limit | Monthly budget limit in USD | `number` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| alert\_email\_parameter | Name of an SSM String parameter in this account holding the email address budget and cost-anomaly alerts reach, beside any budget\_alert\_emails. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. AWS Budgets and Cost Anomaly Detection email it directly. Empty adds no recipient. | `string` | `""` | no |
| anomaly\_threshold | Dollar threshold for anomaly alerts | `number` | `100` | no |
| budget\_alert\_emails | Email addresses for budget notifications | `list(string)` | `[]` | no |
| budget\_alert\_thresholds | Percentage thresholds for budget alerts | `list(number)` | <pre>[<br/>  50,<br/>  80,<br/>  100,<br/>  120<br/>]</pre> | no |
| enable\_anomaly\_detection | Enable AWS Cost Anomaly Detection | `bool` | `true` | no |
| enable\_tenant\_anomaly\_detection | Watch each tenant's spend for anomalies: one Cost Anomaly Detection monitor per PlatformId in tenant\_platform\_ids, alerting the cost-alerts topic as soon as a tenant's anomaly reaches tenant\_anomaly\_threshold. PlatformId must be an active cost allocation tag, or the monitors see no spend: a payer activates it, in an organization through cost\_allocation\_tag\_keys in the management repository's org-cost leaf, and in an account that belongs to no organization in its own Billing and Cost Management console (docs/operations.md, Budget Alerts). | `bool` | `false` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| tenant\_anomaly\_threshold | Dollar threshold for tenant anomaly alerts | `number` | `100` | no |
| tenant\_platform\_ids | The PlatformId of each tenant whose spend gets its own anomaly monitor: <cluster\_name>-<platform>, the value tenant-substrate tags every one of that tenant's datastores with, and the operator's budgets query. Kept by hand, so it drifts from the Platform CRs: change it with the environment's tenants.selection.yaml. Read only while enable\_tenant\_anomaly\_detection is on. | `set(string)` | `[]` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| anomaly\_monitor\_arn | Cost anomaly monitor ARN |
| anomaly\_subscription\_arn | Cost anomaly subscription ARN |
| budget\_id | The ID of the monthly budget |
| budget\_name | The name of the monthly budget |
<!-- END_TF_DOCS -->
