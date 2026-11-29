# fleet-unwedge

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| portal\_role\_arn | ARN of the management-account portal worker role allowed to assume this unwedge role (the only trusted principal — portal's break-glass force-unwedge path). Distinct from fleet-vend's hub trust on purpose: vending stays the hub's, teardown-of-a-wedge is portal's, and the vend role's trust never widens. | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| external\_id | sts:ExternalId portal must present when assuming the unwedge role (confused-deputy guard; not a secret) | `string` | `"eks-fleet-unwedge"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| unwedge\_permissions\_boundary\_arn | ARN of the permissions boundary capping the unwedge role |
| unwedge\_role\_arn | ARN of the cross-account eks-fleet break-glass unwedge role |
| unwedge\_role\_name | Name of the cross-account eks-fleet break-glass unwedge role |
<!-- END_TF_DOCS -->
