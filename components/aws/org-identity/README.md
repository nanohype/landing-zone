# org-identity

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| account\_assignments | Group-to-permission-set assignments against NAMED accounts.<br/><br/>The account is named, not identified. Account ids are real identifiers and this is a<br/>public tree, and a pasted id goes stale in silence the day an account is recreated —<br/>the assignment still applies, to nothing. The name resolves against the organization<br/>at apply time, and a name the organization does not have fails the apply saying which.<br/><br/>For a permission set that should reach every account, use org\_wide\_assignments<br/>instead of enumerating them here. | <pre>list(object({<br/>    group          = string<br/>    permission_set = string<br/>    account_name   = string<br/>  }))</pre> | `[]` | no |
| groups | Map of Identity Store groups to create | <pre>map(object({<br/>    description = string<br/>  }))</pre> | `{}` | no |
| org\_wide\_assignments | Group-to-permission-set assignments that apply to EVERY account in the organization.<br/><br/>Some roles are org-wide by nature — an auditor that reads one account of several is<br/>not auditing. Expressing that as "all accounts" rather than as a list is what makes<br/>adding an account to the organization not silently leave it unaudited, which is the<br/>failure a list produces and never reports.<br/><br/>Use account\_assignments for anything that should reach some accounts and not others. | <pre>list(object({<br/>    group          = string<br/>    permission_set = string<br/>  }))</pre> | `[]` | no |
| permission\_sets | Map of SSO permission sets to create | <pre>map(object({<br/>    description      = string<br/>    session_duration = optional(string, "PT8H")<br/>    managed_policies = optional(list(string), [])<br/>    inline_policy    = optional(string)<br/>    boundary_policy  = optional(string)<br/>  }))</pre> | `{}` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| group\_ids | Map of group name to group ID |
| identity\_store\_id | Identity Store ID |
| permission\_set\_arns | Map of permission set name to ARN |
| sso\_instance\_arn | SSO instance ARN |
<!-- END_TF_DOCS -->
