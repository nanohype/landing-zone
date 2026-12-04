# org-backup

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| backup\_policy | The org backup floor, generated into the Organizations BACKUP\_POLICY document shape. It<br/>selects resources by the BackupPolicy tag (tag\_key / tag\_values), backs them up on the<br/>schedule into each member account's target vault, and — when copy\_to\_central\_vault\_arn is<br/>set — copies each recovery point to the central backup account's vault. iam\_role\_arn uses<br/>the $account variable so it resolves to a role in each member account. target\_vault\_name<br/>defaults to "Default" so the floor works in an account that never deployed its own backup<br/>component. cold\_storage\_after\_days = 0 leaves cold-storage transition unset. | <pre>object({<br/>    plan_name                 = optional(string, "org-baseline")<br/>    rule_name                 = optional(string, "daily")<br/>    regions                   = optional(list(string), ["us-east-1"])<br/>    schedule                  = optional(string, "cron(0 5 ? * * *)")<br/>    start_window_minutes      = optional(number, 60)<br/>    target_vault_name         = optional(string, "Default")<br/>    delete_after_days         = optional(number, 35)<br/>    cold_storage_after_days   = optional(number, 0)<br/>    iam_role_arn              = optional(string, "arn:aws:iam::$account:role/service-role/AWSBackupDefaultServiceRole")<br/>    tag_key                   = optional(string, "BackupPolicy")<br/>    tag_values                = optional(list(string), ["daily"])<br/>    copy_to_central_vault_arn = optional(string, "")<br/>    copy_delete_after_days    = optional(number, 35)<br/>  })</pre> | `{}` | no |
| delegated\_admin\_account\_id | The account to register as the AWS Backup delegated administrator (the dedicated backup account). Required when register\_delegated\_admin is true. | `string` | `""` | no |
| enable\_cross\_account\_backup | Enable org-wide cross-account backup (aws\_backup\_global\_settings). The prerequisite for a workload account copying recovery points into the central backup account's vault. | `bool` | `true` | no |
| register\_delegated\_admin | Register a delegated administrator for AWS Backup, so the backup account administers backup centrally instead of the management account. | `bool` | `false` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| target\_ids | Organization root, OU, or account IDs to attach the backup policy to. Attach at the root or a parent OU so every member account inherits the floor. | `list(string)` | `[]` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| cross\_account\_backup\_enabled | Whether org-wide cross-account backup was enabled by this component. |
| policy\_arn | ARN of the Organizations backup policy. |
| policy\_id | ID of the Organizations backup policy. |
<!-- END_TF_DOCS -->
