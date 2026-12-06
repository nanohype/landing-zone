# model-import

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production). A segment of the staging bucket name, the import role name and the SSM discovery prefix, so two environments sharing one account do not collide. | `string` | n/a | yes |
| region | AWS region. The staging bucket and the import service role are region-scoped — S3's namespace is global and IAM's is account-global — so the region is part of every derived name. The imported model itself is stored and managed by Bedrock, not by this component. | `string` | n/a | yes |
| force\_destroy\_buckets | Allow the staging bucket to be destroyed while it still holds objects, in any environment.<br/>Development already allows it unconditionally; this is the opt-in for everywhere else.<br/><br/>Low stakes here relative to the other components that carry this flag: the bucket holds<br/>staged Hugging Face weight files, which are re-uploadable from the upstream model, and the<br/>imported model itself is stored by Bedrock and unaffected by anything this component does.<br/>The cost of a wrong answer is re-staging, not data loss. | `bool` | `false` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: the import role Bedrock assumes. Empty (default) = no boundary. | `string` | `""` | no |
| staging\_noncurrent\_expiration\_days | Delete non-current versions of staged weight objects after N days. Staged Hugging Face weight files are large and re-uploadable, so superseded versions are expired promptly. | `number` | `7` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| import\_role\_arn | ARN of the IAM service role Bedrock assumes to read staged weights during a CreateModelImportJob |
| staging\_bucket\_arn | ARN of the model-import staging bucket |
| staging\_bucket\_name | Name of the account+region-scoped S3 bucket where open-weight model files are staged for Bedrock Custom Model Import |
<!-- END_TF_DOCS -->
