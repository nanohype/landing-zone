# org-security

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| alert\_email\_endpoints | Email addresses for security alert notifications | `list(string)` | `[]` | no |
| enable\_cross\_region\_aggregation | Enable Security Hub cross-region finding aggregation | `bool` | `false` | no |
| enable\_guardduty | Enable GuardDuty detector | `bool` | `true` | no |
| enable\_security\_hub | Enable Security Hub | `bool` | `true` | no |
| guardduty\_features | GuardDuty feature toggles | <pre>object({<br/>    s3_protection           = optional(bool, true)<br/>    eks_audit_logs          = optional(bool, true)<br/>    eks_runtime_monitoring  = optional(bool, true)<br/>    malware_protection      = optional(bool, true)<br/>    rds_login_events        = optional(bool, false)<br/>    lambda_network_activity = optional(bool, false)<br/>  })</pre> | `{}` | no |
| member\_accounts | Map of member accounts to enroll in GuardDuty and Security Hub | <pre>map(object({<br/>    account_id = string<br/>    email      = string<br/>  }))</pre> | `{}` | no |
| securityhub\_standards | List of Security Hub standards ARNs to enable | `list(string)` | <pre>[<br/>  "arn:aws:securityhub:::ruleset/cis-aws-foundations-benchmark/v/3.0.0",<br/>  "arn:aws:securityhub:::standards/aws-foundational-security-best-practices/v/1.0.0"<br/>]</pre> | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| guardduty\_detector\_id | GuardDuty detector ID |
| securityhub\_arn | Security Hub account ARN |
| sns\_topic\_arn | Security alerts SNS topic ARN |
<!-- END_TF_DOCS -->
