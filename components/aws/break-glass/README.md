# break-glass

An emergency administrator role for one workload account. It is for an incident where the
account's own IAM is misconfigured or compromised, so a principal inside the account cannot
be trusted to fix it. The role lets a principal in another account act as administrator, and
it announces every use. [RB-003](../../../docs/runbooks.md#rb-003-break-glass-access) is the
procedure for using it.

## What it builds

- **The role**, `<environment>-break-glass`, with `AdministratorAccess`. A session lasts at
  most `max_session_duration` seconds (default 3600). The trust admits only the root of each
  account in `trusted_account_ids`, and only with MFA (`aws:MultiFactorAuthPresent`).
- **A permissions boundary**, on unless `enable_permissions_boundary = false`. It allows
  everything, then denies the IAM writes a session could use to outlast the incident:
  creating or deleting users, roles and policies, creating access keys, attaching or inlining
  a policy on a role or user, detaching or deleting a role's policy, publishing a policy
  version, rewriting a trust policy, and replacing or removing a boundary. It also denies
  `sts:AssumeRole` and every `organizations:*` action.
- **Detection.** The `<environment>-break-glass-detection` EventBridge rule matches
  CloudTrail's `AssumeRole` record for the role. It publishes the record to the
  `<environment>-break-glass-alert` SNS topic, which is encrypted with its own CMK. The topic
  pages the URL in `paging_endpoint_parameter` and emails the address in
  `alert_email_parameter`, both read from the account's SSM parameters, and each address in
  `notification_emails`.
- **A record of each use.** The rule also writes the record to the `/<environment>/break-glass`
  log group, which keeps it for 365 days. EventBridge writes there through the log resource
  policy `<environment>-break-glass-events`, which lets `events.amazonaws.com` and
  `delivery.logs.amazonaws.com` create streams and put events in that group alone.
- **An alarm on delivery.** `<environment>-break-glass-delivery-failed` fires when the rule
  fails to deliver to the topic or the log group (its `FailedInvocations`). It publishes
  through CloudWatch, not the EventBridge path it watches.
- **The role's ARN in SSM**, at `/<environment>/break-glass/role-arn`.

## Why another account

The trust names other accounts on purpose. Break-glass is for the case where this account's
IAM cannot be trusted, and a principal inside the account depends on that same IAM. So the
component refuses an empty `trusted_account_ids`, which would be a role nobody can assume. It
also refuses `123456789012`, the placeholder id for the management account. A role trusting
it is assumable by nobody, yet reads as configured.

## Deploy

An account has this role only once its leaf
(`live/aws/workload-<env>/us-east-1/<env>/break-glass`) names a trusted account and is
applied. A leaf whose `trusted_account_ids` is empty is refused, and creates no role. The
account meant to hold the emergency operators is the management account, so a leaf can name
it only once that account exists. To stand the role up in an account:

1. Set `trusted_account_ids` in the leaf to the management account's id.
2. Make sure the account holds the alert parameters the leaf names, its paging URL and its
   alert email (`docs/operations.md`, Alert recipients). The plan fails while one is missing.
3. Apply the leaf. The paging service confirms its subscription during the apply. Each email
   address receives a subscription confirmation from SNS, and the alert reaches it only once
   confirmed.
4. Follow RB-003 once from the management account, MFA included, and check that the alert
   arrives and that the assumption is in the `/<environment>/break-glass` log group.

## Testing

`tofu test` (`tests/break-glass.tftest.hcl`) runs against a mocked provider. It asserts that:

- the trust requires MFA and names only the trusted accounts' roots, never a wildcard;
- the boundary denies the self-escalation verbs and `organizations:*`, is attached to the
  role, and the session is bounded;
- the alert topic is encrypted and grants its publishers;
- the rule's delivery failures are alarmed;
- the rule writes each assumption to the log group, whose resource policy admits EventBridge;
- an empty trust list and the management-account placeholder are both refused.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| trusted\_account\_ids | AWS account IDs allowed to assume the break-glass role. Every entry becomes<br/>an `arn:<partition>:iam::<id>:root` principal on the role's trust policy,<br/>MFA-gated.<br/><br/>No default, and both an empty list and the documented management-account<br/>placeholder are refused, because either produces the same outcome: an<br/>AdministratorAccess role that nobody can assume, on the one control whose<br/>entire purpose is to work when everything else does not. A role that reads<br/>as configured and is not is worse than an absent one — the absence is at<br/>least visible before the emergency. | `list(string)` | n/a | yes |
| alert\_email\_parameter | Name of an SSM String parameter in this account holding the alert email address. Set, the break-glass alert topic subscribes it, beside any literal addresses. The address stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. AWS emails a confirmation link that the address must follow before it receives anything. Empty adds no recipient. | `string` | `""` | no |
| enable\_permissions\_boundary | Enable permissions boundary on break-glass role | `bool` | `true` | no |
| max\_session\_duration | Maximum session duration in seconds for break-glass role | `number` | `3600` | no |
| notification\_emails | Email addresses for break-glass usage notifications | `list(string)` | `[]` | no |
| paging\_endpoint\_parameter | Name of an SSM String parameter in this account holding the paging service's HTTPS integration URL. Set, the break-glass alert topic, which fires when the break-glass role is assumed, subscribes it over HTTPS. The URL stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt. Empty pages no one. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| detection\_log\_group\_arn | ARN of the CloudWatch Logs group the detection rule writes each break-glass assumption to |
| detection\_rule\_name | Name of the EventBridge rule that detects break-glass role assumption |
| role\_arn | ARN of the break-glass IAM role |
| role\_name | Name of the break-glass IAM role |
| sns\_topic\_arn | ARN of the SNS topic for break-glass alerts |
<!-- END_TF_DOCS -->
