# backup

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| alert\_email\_parameter | Name of an SSM String parameter in this account holding the alert email address. Set, the backup notifications topic, which carries failed backup, copy and restore-test jobs, subscribes it, beside any literal addresses. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. AWS emails a confirmation link that the address must follow before it receives anything. Empty adds no recipient. | `string` | `""` | no |
| backup\_plans | Map of backup plan configurations | <pre>map(object({<br/>    schedule           = string<br/>    retention_days     = number<br/>    cold_storage_after = optional(number)<br/>    copy_action = optional(object({<br/>      destination_vault_arn = string<br/>      retention_days        = number<br/>    }))<br/>  }))</pre> | <pre>{<br/>  "daily": {<br/>    "retention_days": 7,<br/>    "schedule": "cron(0 3 * * ? *)"<br/>  }<br/>}</pre> | no |
| central\_vault\_arn | ARN of the central backup vault (components/aws/shared-backup) every plan rule copies its<br/>recovery points to. Empty emits no copy action. When set, each plan without its own<br/>copy\_action override copies to this vault with the plan's own retention.<br/><br/>Live leaves wire this via live/\_envcommon/aws/backup.hcl: composed from the backup<br/>account catalog, the vault's region.hcl, and the `<env>-central-backup-vault` naming<br/>convention. Cross-account SSM is not readable from workload accounts, so the ARN is a<br/>known input rather than a looked-up one. Empty remains valid for unit tests and for a<br/>greenfield account that has not stood up shared-backup yet. | `string` | `""` | no |
| enable\_vault\_lock | Enable the local vault lock (GOVERNANCE mode — deletable by an explicit override permission, never the irreversible COMPLIANCE door). Recommended for production. | `bool` | `false` | no |
| kms\_deletion\_window | KMS key deletion window in days | `number` | `30` | no |
| max\_retention\_days | Maximum retention the local vault lock enforces (governance mode). Ignored when enable\_vault\_lock is false. | `number` | `365` | no |
| min\_retention\_days | Minimum retention the local vault lock enforces (governance mode). Ignored when enable\_vault\_lock is false. | `number` | `1` | no |
| notification\_emails | Email addresses for backup failure notifications | `list(string)` | `[]` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: the AWS Backup service role. Empty (default) = no boundary. | `string` | `""` | no |
| restore\_testing | Scheduled AWS Backup restore testing — an untested backup is a belief, not a recovery. When<br/>enabled, a restore testing plan restores recent recovery points on a schedule and reports,<br/>with no human initiating it, proving the recovery point is usable. resource\_types are the<br/>AWS Backup protected-resource types to test (the platform backs up Aurora, DynamoDB, EFS,<br/>S3); each becomes a selection restoring all protected resources of that type via the backup<br/>role. Disabled by default because a restore test provisions and tears down real resources<br/>(real, if brief, cost); enable per environment. | <pre>object({<br/>    enabled                 = optional(bool, false)<br/>    schedule                = optional(string, "cron(0 5 ? * 1 *)")<br/>    start_window_hours      = optional(number, 24)<br/>    selection_window_days   = optional(number, 7)<br/>    validation_window_hours = optional(number, 1)<br/>    resource_types          = optional(list(string), ["Aurora", "DynamoDB"])<br/>  })</pre> | `{}` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| backup\_role\_arn | ARN of the IAM role used by AWS Backup |
| notification\_topic\_arn | ARN of the SNS topic for backup notifications |
| plan\_arns | Map of backup plan ARNs |
| vault\_arn | ARN of the backup vault |
| vault\_name | Name of the backup vault |
<!-- END_TF_DOCS -->
