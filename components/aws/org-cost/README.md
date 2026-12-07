# org-cost

## Cost allocation tags

A user-defined tag reaches Cost Explorer and the Cost and Usage Report only once it is activated as a cost allocation tag in the management account. `cost_allocation_tag_keys` activates each key it names, and removing a key deactivates it. It defaults to an empty list, so the first apply activates nothing.

AWS lists a key only after a resource carrying it has billed, up to 24 hours later, and an apply naming a key it does not list yet fails. So a key goes into the management leaf only once AWS lists it. For `karpenter.sh/nodepool`, a day or more after Karpenter's first nodes have run in any account:

```bash
aws ce list-cost-allocation-tags --tag-keys karpenter.sh/nodepool --region us-east-1 \
  --query 'CostAllocationTags[].[TagKey,Status]' --output text
# karpenter.sh/nodepool  Inactive   <- listed: add it to the leaf
#                                   <- nothing: it has not billed yet; check again the next day
```

Then add `cost_allocation_tag_keys = ["karpenter.sh/nodepool"]` to `live/aws/management/us-east-1/org/org-cost/terragrunt.hcl`, and apply that leaf from the management account. The plan shows one `aws_ce_cost_allocation_tag` to create.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| org\_budget\_limit | Organization-wide monthly budget limit in USD | `number` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| anomaly\_threshold | Dollar threshold for anomaly alerts | `number` | `100` | no |
| backup\_policy | Value of the BackupPolicy tag stamped on this component's record buckets,<br/>matching an aws\_backup\_selection key in the backup component so the central<br/>plan's tag selector picks them up.<br/><br/>Empty (the default) stamps nothing. Opt-in rather than fail-safe because<br/>enrolling a resource in a plan is a billed act, and a component that enrolled<br/>every bucket it created would put backup cost in an account whose operator<br/>never asked for it.<br/><br/>Worth a deliberate decision here rather than elsewhere: these buckets hold the<br/>org's audit record, and S3 versioning protects an object from being<br/>overwritten, not the bucket from being emptied by someone who can empty it. | `string` | `""` | no |
| budget\_alert\_emails | Email addresses for budget and anomaly notifications | `list(string)` | `[]` | no |
| budget\_alert\_thresholds | Percentage thresholds for budget alerts | `list(number)` | <pre>[<br/>  50,<br/>  80,<br/>  100,<br/>  120<br/>]</pre> | no |
| cost\_allocation\_tag\_keys | User-defined tag keys to activate as cost allocation tags, so Cost Explorer and the CUR can group spend by them: karpenter.sh/nodepool, for one. AWS lists a key only once a resource carrying it has billed, up to 24 hours after, and an apply naming a key it does not list yet fails. Add a key after it has billed. Empty, the default, activates none. | `list(string)` | `[]` | no |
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
