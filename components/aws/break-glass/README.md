# break-glass

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| trusted\_account\_ids | AWS account IDs allowed to assume the break-glass role. Every entry becomes<br/>an `arn:<partition>:iam::<id>:root` principal on the role's trust policy,<br/>MFA-gated.<br/><br/>No default, and both an empty list and the documented management-account<br/>placeholder are refused, because either produces the same outcome: an<br/>AdministratorAccess role that nobody can assume, on the one control whose<br/>entire purpose is to work when everything else does not. A role that reads<br/>as configured and is not is worse than an absent one — the absence is at<br/>least visible before the emergency. | `list(string)` | n/a | yes |
| enable\_permissions\_boundary | Enable permissions boundary on break-glass role | `bool` | `true` | no |
| max\_session\_duration | Maximum session duration in seconds for break-glass role | `number` | `3600` | no |
| notification\_emails | Email addresses for break-glass usage notifications | `list(string)` | `[]` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| detection\_rule\_name | Name of the EventBridge rule that detects break-glass role assumption |
| role\_arn | ARN of the break-glass IAM role |
| role\_name | Name of the break-glass IAM role |
| sns\_topic\_arn | ARN of the SNS topic for break-glass alerts |
<!-- END_TF_DOCS -->
