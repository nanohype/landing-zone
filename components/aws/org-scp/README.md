# org-scp

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| allowed\_regions | Regions the RegionRestriction and DenyBedrockEgressOutsideRegion guardrails allow; every request outside them is denied. | `list(string)` | n/a | yes |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| guardrail\_targets | Where each shipped guardrail binds: guardrail name (see guardrails.tf) -> OU or account ids. A guardrail with no entry is created and attached nowhere. | `map(list(string))` | `{}` | no |
| policies | Operator-authored Service Control Policies to create and attach beside the shipped guardrails | <pre>map(object({<br/>    description = string<br/>    policy      = string<br/>    target_ids  = list(string)<br/>  }))</pre> | `{}` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| policy\_arns | Map of SCP policy name to policy ARN |
| policy\_ids | Map of SCP policy name to policy ID |
<!-- END_TF_DOCS -->
