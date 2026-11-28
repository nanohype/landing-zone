# secrets

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | Name of the EKS cluster this environment's secrets serve. Uniform envcommon interface input; this component provisions no cluster-bound resources and does not consume it. | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| enable\_key\_rotation | Enable automatic KMS key rotation | `bool` | `true` | no |
| kms\_deletion\_window | KMS key deletion window in days | `number` | `7` | no |
| secret\_path\_prefix | SSM/Secrets Manager path prefix | `string` | `"/platform"` | no |
| secrets | Platform secrets to create. Sensitive: secret\_string payloads must never surface in plan output, CLI diffs, or CI logs. | <pre>map(object({<br/>    description             = optional(string, "")<br/>    recovery_window_in_days = optional(number, 30)<br/>    secret_string           = optional(string, null)<br/>    generate_random         = optional(bool, false)<br/>    random_length           = optional(number, 32)<br/>  }))</pre> | `{}` | no |
| separate\_logs\_key | Mint a second CMK for the log path instead of encrypting logs and data with one key.<br/><br/>Shared (default, false): one key carries every service grant — Secrets Manager, CloudWatch<br/>Logs, and Bedrock's invocation-log delivery. `logs_kms_key_arn` and `kms_key_arn` are the<br/>same ARN. One key to rotate, one to audit, one bill.<br/><br/>Separate (true): the log-path grants MOVE off the secrets key onto a second key aliased<br/>`<environment>-platform-logs`. The secrets key keeps only the account root and Secrets<br/>Manager; the logs key gets CloudWatch Logs and Bedrock. That is what buys the posture where<br/>a principal able to read operational logs cannot, by that grant, decrypt platform data —<br/>with one key there is no such boundary to hold, whatever a policy says.<br/><br/>The grants MOVE rather than being copied, deliberately. A logs key that is separate but<br/>where the secrets key still admits `logs.<region>.amazonaws.com` would let a log group<br/>encrypt with either, which is the appearance of a boundary and none of the substance.<br/><br/>The consequence of moving them is that a consumer still passing the secrets key where a log<br/>group expects one fails at `CreateLogGroup` rather than quietly encrypting logs under the<br/>data key — read `logs_kms_key_arn`, which is correct in both modes.<br/><br/>Flip it per environment, not per fleet: separation is worth its second key where the log<br/>reader and the data reader are different people, and is overhead where they are the same<br/>one. It is not retroactive. Changing it re-points what NEW objects and log events are<br/>encrypted with; everything already written stays under the key that wrote it, and stays<br/>readable only to a principal that can still decrypt with that key. | `bool` | `false` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| kms\_alias\_arn | KMS alias ARN for platform secrets |
| kms\_key\_arn | KMS key ARN for platform secrets encryption |
| kms\_key\_id | KMS key ID for platform secrets encryption |
| logs\_kms\_key\_arn | KMS key ARN for the log path — CloudWatch log groups and Bedrock invocation-log delivery. Equal to kms\_key\_arn when separate\_logs\_key is false, which is the default. Published in both modes so consumers read one contract rather than branching on the mode; a consumer that passes kms\_key\_arn here instead is correct only by accident, and stops being correct the moment an environment separates. |
| secret\_arns | Map of secret key to Secrets Manager secret ARN |
| secret\_names | Map of secret key to Secrets Manager secret name |
<!-- END_TF_DOCS -->
