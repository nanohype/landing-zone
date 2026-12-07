# service-quotas

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| alert\_email\_parameter | Name of an SSM String parameter in this account holding the alert email address. Set, the quota alerts topic subscribes it, beside any literal addresses. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. AWS emails a confirmation link that the address must follow before it receives anything. Empty adds no recipient. | `string` | `""` | no |
| monitored\_quotas | Service quotas to alarm on utilization.<br/><br/>A quota can only be alarmed if AWS publishes a usage metric for it — Service<br/>Quotas returns that as `UsageMetric`, and it is empty for most quotas. There<br/>is no dimension set that makes an alarm work without one, so this component<br/>fails the plan rather than creating an alarm that can never leave<br/>INSUFFICIENT\_DATA. Check before adding an entry with<br/>`aws service-quotas get-service-quota --service-code <svc> --quota-code <code> --query 'Quota.UsageMetric'`. | <pre>map(object({<br/>    service_code = string<br/>    quota_code   = string<br/>    description  = string<br/>  }))</pre> | <pre>{<br/>  "lambda_concurrent": {<br/>    "description": "Lambda concurrent executions",<br/>    "quota_code": "L-B99A9384",<br/>    "service_code": "lambda"<br/>  },<br/>  "vpc_per_region": {<br/>    "description": "VPCs per region",<br/>    "quota_code": "L-F678F1CE",<br/>    "service_code": "vpc"<br/>  }<br/>}</pre> | no |
| notification\_emails | Email addresses for quota alert notifications | `list(string)` | `[]` | no |
| quota\_threshold\_percent | Percentage threshold for quota alarms (0-100) | `number` | `80` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| alarm\_arns | Map of CloudWatch alarm ARNs for quota monitoring |
| current\_quotas | Map of current service quota values |
| sns\_topic\_arn | ARN of the SNS topic for quota alerts |
<!-- END_TF_DOCS -->
