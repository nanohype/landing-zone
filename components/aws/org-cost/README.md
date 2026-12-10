# org-cost

## Cost allocation tags

A user-defined tag reaches Cost Explorer, the Cost and Usage Report and a budget's tag filter only once it is activated as a cost allocation tag in the management account. `cost_allocation_tag_keys` activates each key it names, and removing a key deactivates it. It defaults to an empty list, so the first apply activates nothing.

Two keys come first:

- **`Environment`**, which `live/root.hcl` stamps on every resource as a default tag. Each `cost` component's budget filters on `user:Environment$<env>`, so until `Environment` is active, every per-environment budget sees $0 and never alerts.
- **`PlatformId`**, which tenant-substrate stamps on every tenant datastore, so that spend can be grouped by Platform.

`karpenter.sh/nodepool` follows once Karpenter's nodes have run, so that node spend can be grouped by NodePool.

AWS lists a key only after a resource carrying it has billed, up to 24 hours later, and an apply naming a key it does not list yet fails. So a key goes into the management leaf only once AWS lists it, a day or more after the first resources carrying it have run in any account:

```bash
aws ce list-cost-allocation-tags --tag-keys Environment PlatformId karpenter.sh/nodepool --region us-east-1 \
  --query 'CostAllocationTags[].[TagKey,Status]' --output text
# Environment  Inactive   <- listed: add it to the leaf
#                         <- a key missing from the output has not billed yet; check again the next day
```

Then add each listed key to `cost_allocation_tag_keys` in the management repository's `live/aws/management/us-east-1/org/org-cost/terragrunt.hcl` (`["Environment", "PlatformId"]` once both are listed), and apply that leaf there, from the management account. The leaf in this repository is its reference wiring (`live/aws/management/README.md`). The plan shows one `aws_ce_cost_allocation_tag` to create per key.

### An account in no organization

Only a payer activates cost allocation tags: the management account in an organization, or an account that belongs to none, which is its own payer. A member account cannot. So an estate of one account outside any organization has no management account to apply this component from, and activates the keys once, by hand, in that account's own Billing and Cost Management console:

1. A day or more after the account's first resources carrying `Environment` have run, open **Cost allocation tags** and filter the **User-defined cost allocation tags** for `Environment`. A key appears there only once a resource carrying it has billed: if it is not listed yet, look again the next day.
2. Select `Environment`, and `PlatformId` once a tenant's datastores have billed, then **Activate**. AWS can take up to a day more to apply an activation to Cost Explorer and the budgets. `karpenter.sh/nodepool` follows the same way once Karpenter's nodes have run.
3. Read the activation back, as above:

```bash
aws ce list-cost-allocation-tags --tag-keys Environment PlatformId --region us-east-1 \
  --query 'CostAllocationTags[].[TagKey,Status]' --output text
# Environment  Active
# PlatformId   Active   <- or missing until a tenant's datastores have billed
```

An activation is the account's, not a component's: no state holds it and no destroy removes it, so it is done once. Should the account later join an organization, its management account activates the keys from then on, through this component.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| org\_budget\_limit | Organization-wide monthly budget limit in USD | `number` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| alert\_email\_parameter | Name of an SSM String parameter in this account holding the email address budget and cost-anomaly alerts reach, beside any budget\_alert\_emails. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. AWS Budgets and Cost Anomaly Detection email it directly. Empty adds no recipient. | `string` | `""` | no |
| anomaly\_threshold | Dollar threshold for anomaly alerts | `number` | `100` | no |
| backup\_policy | Value of the BackupPolicy tag stamped on this component's record buckets,<br/>matching an aws\_backup\_selection key in the backup component so the central<br/>plan's tag selector picks them up.<br/><br/>Empty (the default) stamps nothing. Opt-in rather than fail-safe because<br/>enrolling a resource in a plan is a billed act, and a component that enrolled<br/>every bucket it created would put backup cost in an account whose operator<br/>never asked for it.<br/><br/>Worth a deliberate decision here rather than elsewhere: these buckets hold the<br/>org's audit record, and S3 versioning protects an object from being<br/>overwritten, not the bucket from being emptied by someone who can empty it. | `string` | `""` | no |
| budget\_alert\_emails | Email addresses for budget and anomaly notifications | `list(string)` | `[]` | no |
| budget\_alert\_thresholds | Percentage thresholds for budget alerts | `list(number)` | <pre>[<br/>  50,<br/>  80,<br/>  100,<br/>  120<br/>]</pre> | no |
| cost\_allocation\_tag\_keys | User-defined tag keys to activate as cost allocation tags, so Cost Explorer, the CUR and budget tag filters can use them. Environment comes first: every cost budget filters on it and sees $0 until it is active. PlatformId, which tenant-substrate stamps on each tenant datastore, comes next. AWS lists a key only once a resource carrying it has billed, up to 24 hours after, and an apply naming a key it does not list yet fails. Add a key after it has billed. Empty, the default, activates none. | `list(string)` | `[]` | no |
| cost\_categories | Map of cost categories to create | <pre>map(object({<br/>    rule_version  = optional(string, "CostCategoryExpression.v1")<br/>    default_value = optional(string, "Other")<br/>    rules = list(object({<br/>      value = string<br/>      rule = object({<br/>        tags = object({<br/>          key    = string<br/>          values = list(string)<br/>        })<br/>      })<br/>    }))<br/>  }))</pre> | `{}` | no |
| enable\_anomaly\_detection | Enable AWS Cost Anomaly Detection monitors | `bool` | `true` | no |
| enable\_compute\_optimizer | Enable AWS Compute Optimizer org-wide enrollment | `bool` | `true` | no |
| enable\_cur\_export | Enable CUR 2.0 data export | `bool` | `false` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| anomaly\_monitor\_account\_arn | Cost anomaly monitor (by linked account) ARN |
| anomaly\_monitor\_service\_arn | Cost anomaly monitor (by service) ARN |
| anomaly\_subscription\_arn | Cost anomaly subscription ARN |
| budget\_id | The ID of the org monthly budget |
| budget\_name | The name of the org monthly budget |
| cost\_category\_arns | Map of cost category name to ARN |
| cur\_export\_bucket\_name | CUR 2.0 export S3 bucket name |
| cur\_export\_iam\_principal\_data | Whether the CUR 2.0 export carries caller-identity (IAM principal) allocation data. Without it there is no line\_item\_iam\_principal column and no iamPrincipal/* tag columns, so Amazon Bedrock spend cannot be attributed to anything. |
| cur\_export\_name | CUR 2.0 export name. The data lands under `<prefix>/<name>/` in the export bucket. |
| cur\_export\_prefix | S3 key prefix the CUR 2.0 export delivers under. |
<!-- END_TF_DOCS -->
