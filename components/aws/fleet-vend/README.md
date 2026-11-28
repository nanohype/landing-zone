# fleet-vend

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| hub\_role\_arn | ARN of the management-account eks-fleet-crossplane role allowed to assume this vend role (the only trusted principal) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| external\_id | sts:ExternalId the hub must present when assuming the vend role (confused-deputy guard; not a secret) | `string` | `"eks-fleet"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| iam\_path | IAM path under which the vend role and cluster roles are created |
| vend\_permissions\_boundary\_arn | ARN of the permissions boundary capping the vend role and the cluster roles it mints |
| vend\_role\_arn | ARN of the cross-account eks-fleet vend role |
| vend\_role\_name | Name of the cross-account eks-fleet vend role |
<!-- END_TF_DOCS -->
