# cluster-addons

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | EKS cluster name | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| argo\_events\_enabled | Enable Argo Events Pod Identity role | `bool` | `true` | no |
| argo\_workflows\_enabled | Enable Argo Workflows Pod Identity role and S3 bucket | `bool` | `true` | no |
| force\_destroy\_buckets | Allow this component's S3 buckets to be destroyed while they still hold objects, in any<br/>environment. Development already allows it unconditionally; this is the opt-in for<br/>everywhere else, and it INCLUDES the Velero bucket.<br/><br/>Velero is included because a cluster here is agent-managed and often short-lived — eks-fleet<br/>vends spokes with a ttlDays and a hub reaper deletes them on expiry — so a cluster's own<br/>restore points are not meant to outlive it by default. A backup that blocks the teardown of<br/>the disposable thing it was protecting is not protection, it is a stuck reaper and a running<br/>NAT gateway.<br/><br/>Deliberately two acts, not one flag: force\_destroy has no effect until a successful apply<br/>lands it in state, so allowing the destroy and performing it cannot be the same command.<br/><br/>If cluster state needs to survive the cluster, that is what velero\_backup\_policy is for —<br/>it copies the recovery points to the central vault in the backup account (once that<br/>account is provisioned), so emptying this bucket stops being lossy. Set that first if the<br/>restore points matter, then this. | `bool` | `false` | no |
| keda\_enabled | Enable KEDA Pod Identity role | `bool` | `true` | no |
| opencost\_enabled | Enable OpenCost Pod Identity role | `bool` | `true` | no |
| permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role this component creates: the workload identity of each addon. Empty (default) = no boundary. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| velero\_backup\_policy | BackupPolicy tag value for the Velero bucket, naming a plan key in the backup component<br/>(e.g. "daily"). Empty (default) leaves the bucket untagged and out of central backup.<br/><br/>Set it to bring cluster-state restore points into the same durability substrate the tenant<br/>datastores use: the plan copies recovery points to the central vault in the backup<br/>account, so a cluster's backups survive the loss of the account that produced them. The<br/>copy starts once the backup account is provisioned; until then the restore points stay in<br/>this account. Without it, Velero's restore points live only in the account and region of<br/>the cluster they protect.<br/><br/>Setting this also enables S3 Versioning on the bucket, which AWS Backup requires for S3.<br/>Both are billed — the backup itself, and the noncurrent versions Velero's own TTL deletes<br/>leave behind (bounded to 7 days here). | `string` | `""` | no |
| velero\_enabled | Enable Velero Pod Identity role and S3 bucket | `bool` | `true` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| alb\_controller\_policy\_json | Rendered inline IAM policy JSON for the AWS Load Balancer Controller role. Lets tests assert the elbv2.k8s.aws/cluster tag conditions. |
| argo\_events\_policy\_json | Rendered inline IAM policy JSON for the argo-events role (null when disabled). Lets tests assert the SQS/SNS ARN scoping. |
| pod\_identity\_role\_arns | Map of addon Pod Identity role ARNs |
| s3\_bucket\_names | Map of addon S3 bucket names |
<!-- END_TF_DOCS -->
