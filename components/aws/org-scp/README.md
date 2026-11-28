# org-scp

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| policies | Map of Service Control Policies to create and attach | <pre>map(object({<br/>    description = string<br/>    policy      = string<br/>    target_ids  = list(string)<br/>  }))</pre> | `{}` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| policy\_arns | Map of SCP policy name to policy ARN |
| policy\_ids | Map of SCP policy name to policy ID |
<!-- END_TF_DOCS -->
