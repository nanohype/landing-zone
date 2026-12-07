# governance

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | Name of the EKS cluster the Pod Identity association targets. | `string` | n/a | yes |
| cluster\_sg\_id | EKS cluster security group ID | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| tenants | Map of governance tenant configurations | <pre>map(object({<br/>    deletion_protection    = optional(bool, true)<br/>    event_bridge_enabled   = optional(bool, true)<br/>    point_in_time_recovery = optional(bool, true)<br/>    lifecycle_ia_days      = optional(number, 90)<br/>    lifecycle_glacier_days = optional(number, 365)<br/>    archive_retention_days = optional(number, 90)<br/>  }))</pre> | n/a | yes |
| backup\_policy | Value of the BackupPolicy tag stamped on this component's data stores, matching<br/>an aws\_backup\_selection key in the backup component so the central plan's tag<br/>selector picks them up.<br/><br/>Empty (the default) stamps nothing and the stores are backed up by nothing.<br/>That is opt-in rather than fail-safe on purpose: enrolling a resource in a plan<br/>is a billed act, and a component that silently enrolled every store it created<br/>would put backup cost in an account whose operator never asked for it. What the<br/>default must not do is hide the choice — the tag's absence is visible in the<br/>plan, and scripts/check-backup-coverage.py fails on any data store where the<br/>tag can neither be set nor is exempt with a reason. | `string` | `""` | no |
| force\_destroy\_buckets | Permit a full teardown of this component in any environment: empty its S3 audit and<br/>guardrail buckets, and clear deletion protection on its audit and cost tables. Development<br/>already permits both unconditionally; this is the opt-in for everywhere else.<br/><br/>One lever, every gate. A teardown gate that stays armed while its siblings open does not<br/>protect the data — it empties the buckets and then wedges on the tables.<br/><br/>It exists because a cluster here is an agent-managed, often short-lived thing — eks-fleet<br/>vends spokes with a ttlDays and a hub reaper that deletes them on expiry — so a teardown is<br/>an ordinary lifecycle event rather than an emergency. Without this, a reverse teardown of a<br/>non-development spoke wedges on BucketNotEmpty (both buckets are versioned) and leaves the<br/>cluster, VPC and NAT gateways standing and billing.<br/><br/>Deliberately two acts, not one flag: neither takes effect until a successful apply lands<br/>them in state, so an operator (or an agent) must apply with this set and only then destroy.<br/>There is no single command that reaches a populated production audit bucket.<br/><br/>What it exposes: the tenant's audit archive and guardrail artifacts, and the audit and cost<br/>tables (which keep point-in-time recovery — that is a separate control and this flag does<br/>not touch it). Leave it false unless the cluster is genuinely disposable. | `bool` | `false` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: each tenant's workload identities (audit-writer and governance-api). Empty (default) = no boundary. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| tenants | Per-tenant governance resource map |
<!-- END_TF_DOCS -->
