# druid

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | Name of the EKS cluster the Pod Identity association targets. | `string` | n/a | yes |
| cluster\_sg\_id | EKS cluster security group ID. Declared for envcommon interface uniformity and deliberately not read: it is attached to the CONTROL PLANE's ENIs, so no packet a pod sends carries it, and a datastore admitting it accepts connections from nobody. The group that matters is node\_sg\_id. | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| network | VPC placement facts from the network component's `network` output, taken as one object<br/>rather than as loose vpc\_id / subnet scalars that could disagree. The network producer<br/>guarantees the private subnets reside in vpc\_id (built there in create mode, asserted<br/>there in adopt mode), so consuming the object whole is what makes the triple correct by<br/>construction. ownership\_mode is create when this account owns the VPC and adopt when it<br/>participates in a VPC owned by another account (a RAM-shared VPC); in adopt mode druid<br/>mints its own Aurora/MSK security groups in the shared VPC — the AWS-supported participant<br/>pattern — and network-preflight.tf asserts placement at plan. | <pre>object({<br/>    vpc_id             = string<br/>    ownership_mode     = string<br/>    private_subnet_ids = list(string)<br/>    private_subnet_azs = list(string)<br/>  })</pre> | n/a | yes |
| node\_sg\_id | EKS node security group ID — the source of every packet a pod sends out of the cluster, and therefore the only thing a datastore's ingress rule can usefully allow. | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| tenants | Map of Druid tenant configurations | <pre>map(object({<br/>    rds_min_acu         = optional(number, 0.5)<br/>    rds_max_acu         = optional(number, 8)<br/>    rds_backup_days     = optional(number, 7)<br/>    rds_readers         = optional(number, 0)<br/>    msk_enabled         = optional(bool, true)<br/>    deletion_protection = optional(bool, true)<br/>    index_logs_expiry   = optional(number, 30)<br/>    msq_expiry          = optional(number, 1)<br/>  }))</pre> | n/a | yes |
| backup\_policy | Value of the BackupPolicy tag stamped on this component's data stores, matching<br/>an aws\_backup\_selection key in the backup component so the central plan's tag<br/>selector picks them up.<br/><br/>Empty (the default) stamps nothing and the stores are backed up by nothing.<br/>That is opt-in rather than fail-safe on purpose: enrolling a resource in a plan<br/>is a billed act, and a component that silently enrolled every store it created<br/>would put backup cost in an account whose operator never asked for it. What the<br/>default must not do is hide the choice — the tag's absence is visible in the<br/>plan, and scripts/check-backup-coverage.py fails on any data store where the<br/>tag can neither be set nor is exempt with a reason. | `string` | `""` | no |
| force\_destroy\_buckets | Permit a full teardown of this component in any environment: empty its S3 buckets, skip<br/>Aurora's final snapshot, and clear Aurora's deletion protection. Development already<br/>permits all three unconditionally; this is the opt-in for everywhere else.<br/><br/>One lever, every gate. A teardown gate that stays armed while its siblings open does not<br/>protect the data — it destroys the buckets and then wedges on the database, which is<br/>strictly worse than either posture on its own.<br/><br/>It exists because a cluster here is an agent-managed, often short-lived thing — eks-fleet<br/>vends spokes with a ttlDays and a hub reaper that deletes them on expiry — so a teardown is<br/>an ordinary lifecycle event rather than an emergency. Without this, a reverse teardown of a<br/>non-development spoke wedges on BucketNotEmpty / missing final\_snapshot\_identifier and<br/>leaves the cluster, VPC and NAT gateways standing and billing.<br/><br/>Deliberately two acts, not one flag: none of the three take effect until a successful apply<br/>lands them in state, so an operator (or an agent) must apply with this set and only then<br/>destroy. There is no single command that reaches a populated production deepstorage bucket<br/>or drops a production Aurora.<br/><br/>What it exposes: deepstorage holds the tenant's Druid segments — the sole durable copy of<br/>that tenant's historical data on this cluster — and the tenant's Aurora cluster, whose<br/>protection the permitting apply clears. Leave it false unless the cluster is genuinely<br/>disposable. | `bool` | `false` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: each tenant's workload identities (historical, ingestion and query, and msk-client when MSK is on). Empty (default) = no boundary. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| tenant\_outputs | Per-tenant infrastructure outputs |
<!-- END_TF_DOCS -->
