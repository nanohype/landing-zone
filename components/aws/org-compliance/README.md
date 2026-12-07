# org-compliance

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| backup\_policy | Value of the BackupPolicy tag stamped on this component's record buckets,<br/>matching an aws\_backup\_selection key in the backup component so the central<br/>plan's tag selector picks them up.<br/><br/>Empty (the default) stamps nothing. Opt-in rather than fail-safe because<br/>enrolling a resource in a plan is a billed act, and a component that enrolled<br/>every bucket it created would put backup cost in an account whose operator<br/>never asked for it.<br/><br/>Worth a deliberate decision here rather than elsewhere: these buckets hold the<br/>org's audit record, and S3 versioning protects an object from being<br/>overwritten, not the bucket from being emptied by someone who can empty it. | `string` | `""` | no |
| cloudtrail\_s3\_retention | Days to retain CloudTrail logs in S3 before expiration | `number` | `2555` | no |
| config\_rules | Map of AWS Config managed rules to create | <pre>map(object({<br/>    source_identifier = string<br/>    input_parameters  = optional(map(string), {})<br/>  }))</pre> | `{}` | no |
| conformance\_packs | List of AWS Config conformance pack names to deploy | `list(string)` | `[]` | no |
| enable\_cloudtrail | Enable CloudTrail | `bool` | `true` | no |
| enable\_config | Enable AWS Config | `bool` | `true` | no |
| enable\_config\_aggregator | Enable organization-level Config aggregator | `bool` | `false` | no |
| enable\_log\_insights | Enable CloudTrail CloudWatch Logs delivery for Log Insights | `bool` | `true` | no |
| enable\_org\_trail | Enable organization-wide trail (requires AWS Organizations) | `bool` | `true` | no |
| organization\_managed\_rules | AWS Config organization managed rules — a managed rule deployed from this management (or<br/>delegated-admin) account across every member account, so a check evaluates resources in<br/>the workload accounts, not just here. Regular config\_rules above run only in this account;<br/>an org-managed rule is how a cross-account posture check (e.g. backup coverage of resources<br/>that live in workload accounts) is enforced org-wide. resource\_types\_scope narrows which<br/>resource types the rule evaluates; excluded\_accounts opts specific accounts out. | <pre>map(object({<br/>    rule_identifier      = string<br/>    description          = optional(string, "")<br/>    input_parameters     = optional(map(string), {})<br/>    resource_types_scope = optional(list(string), [])<br/>    excluded_accounts    = optional(list(string), [])<br/>  }))</pre> | `{}` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: the Config recorder and aggregator roles, and CloudTrail's CloudWatch Logs delivery role. Empty (default) = no boundary. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| cloudtrail\_arn | CloudTrail ARN |
| cloudtrail\_bucket\_name | CloudTrail S3 bucket name |
| config\_bucket\_name | Config snapshots S3 bucket name |
| config\_recorder\_id | Config recorder ID |
| kms\_key\_arn | Compliance KMS key ARN |
| organization\_managed\_rule\_ids | Map of organization managed Config rule name to rule identifier. |
<!-- END_TF_DOCS -->
