# portal-spoke

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| portal\_hub\_role\_arn | ARN of the portal hub worker role allowed to assume this spoke role (the only trusted principal) | `string` | n/a | yes |
| external\_id | sts:ExternalId the hub worker must present when assuming the spoke role (confused-deputy guard; not a secret) | `string` | `"portal"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| external\_id | The sts:ExternalId portal must present (set as the Account's ExternalID in portal) |
| spoke\_permissions\_boundary\_arn | ARN of the permissions boundary capping the spoke role |
| spoke\_role\_arn | ARN of the portal cross-account spoke role (set as the Account's AssumeRoleARN in portal) |
| spoke\_role\_name | Name of the portal cross-account spoke role |
<!-- END_TF_DOCS -->
