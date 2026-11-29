# shared-backup

The owner side of **central backup**. A dedicated backup account runs this component to hold
the durable copy of every workload account's backups, so a recovery point survives the loss of
the account that produced it. Its region is the one `live/aws/backup/us-east-1/region.hcl` sets,
and the copy survives the loss of a region only when that differs from the workloads' region.

## Where it sits

```
workload account                         backup account
  backup                        ──copy──▶  shared-backup
  (local vault, fast restores)   job       (central vault, durable copy)
```

- **Local vault** (`components/aws/backup`, workload account) — fast in-account restores. Its
  plan rules gain a `copy_action` targeting this component's central vault.
- **Central vault** (this component, backup account) — the copy that survives an
  account-level event. Governance-locked; encrypted with a multi-region CMK.

This closes the seam where a backup living only in the account it protects is one account
event — a compromise, or a confident `DeleteBackupVault` — away from being gone alongside the
thing it protected. It is the data path region-model's backup-and-restore posture (RTO
hours, RPO ~24h) rests on; the posture's cross-region half holds only when the vault's region
differs from the workloads'.

## Cross-account copy authorization

A workload account copying into this vault is authorized on two surfaces, both scoped to the
organization by `aws:PrincipalOrgID` — a wildcard principal that admits exactly this org and
no external account:

1. **Vault access policy** — admits `backup:CopyIntoBackupVault`.
2. **Vault CMK policy** — admits the `Decrypt` / `GenerateDataKey*` / `CreateGrant` actions a
   copy job performs (CreateGrant carries the `GrantIsForAWSResource` guard).

The management account must also have cross-account backup enabled (an org-level AWS Backup
setting; see the `org-backup` component).

## Multi-region CMK

The vault CMK is multi-region because a cross-region restore cannot decrypt with the source
region's key — this is the first key that has to be (region-model R5). Replica keys are minted
per recovery region as a restore path demands one, not eagerly for every region.

## GOVERNANCE, not COMPLIANCE

The vault lock is GOVERNANCE mode: it keeps recovery points from deletion by any principal
without the explicit override permission, but a holder of that override can still remove it.
COMPLIANCE mode (set by `changeable_for_days`) becomes immutable after its grace period and
cannot be removed by anyone including the root account or AWS — the one-way door the estate
already paid tuition on with an S3 object lock. A vault flips to COMPLIANCE only for a named
regulation, recorded in the central-backup ledger at that time. Take the override permission
away from routine roles; do not take the exit away from everyone.

## Deploy

Standing up central backup is a multi-account act:

1. Provision the dedicated backup account and replace the `666666666666` placeholder in
   `live/aws/backup/account.hcl`.
2. Set the real `o-xxxxxxxxxx` organization id in `live/_envcommon/aws/shared-backup.hcl`.
3. Apply this component per environment (`live/aws/backup/us-east-1/<env>/shared-backup`).
4. Workload `backup` leaves already set `central_vault_arn` via
   `live/_envcommon/aws/backup.hcl` — composed from `live/aws/backup/account.hcl`,
   `live/aws/backup/us-east-1/region.hcl`, and the `<env>-central-backup-vault`
   naming convention. No per-leaf wiring step: once step 1 replaces the
   placeholder, the next apply of a workload `backup` leaf adds the copy action.
5. Enable cross-account backup at the org level (`org-backup`).

While `live/aws/backup/account.hcl` carries the `666666666666` placeholder, no ARN is
composed: `central_vault_arn` is empty, no plan rule carries a `copy_action`, and recovery
points stay in the workload account's own vault. Replacing the placeholder composes the ARN
for every workload `backup` leaf, so apply this component (step 3) before the next workload
apply.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| organization\_id | The AWS Organizations id (o-xxxxxxxxxx) that scopes cross-account copy into this vault.<br/>Both the vault access policy and the vault CMK policy admit a wildcard principal bounded<br/>by aws:PrincipalOrgID = this value, so exactly the accounts in this organization — and no<br/>external account — can copy recovery points into the central vault. | `string` | n/a | yes |
| region | AWS region the central vault is placed in. | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| kms\_deletion\_window | KMS key deletion window in days | `number` | `30` | no |
| max\_retention\_days | Maximum retention the governance-locked vault enforces. A copy job with a longer lifecycle is rejected. Bounds how long a recovery point can be pinned in the central vault. | `number` | `365` | no |
| min\_retention\_days | Minimum retention the governance-locked vault enforces. A copy job with a shorter lifecycle is rejected. 1 day matches the workload plans' fast-restore tier; raise per environment. | `number` | `1` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| central\_kms\_key\_arn | ARN of the multi-region CMK the central vault is encrypted with. A recovery region's replica of this key decrypts a cross-region restore. |
| central\_vault\_arn | ARN of the central backup vault. Workload backup components target this as their copy\_action destination. |
| central\_vault\_name | Name of the central backup vault. |
<!-- END_TF_DOCS -->
