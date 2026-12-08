# management — reference wiring for the organization layer

This tree is documentation that CI renders. Nothing here plans or applies it:
no workflow takes the `org` environment, and `task plan`, `task apply` and
`task destroy` refuse it. The account id in `account.hcl` is a placeholder and
stays one.

## Where the applied leaves live

The management account's leaves live in the owner's private management
repository. It holds what this public repository does not: the account's id,
and the values that name the estate, such as the OU and account ids an SCP
binds to, the Identity Center account assignments, the member accounts
GuardDuty and Security Hub enrol, and the principals the RAM shares reach.

That repository keeps this tree's layout and sources every component from this
repository at a pinned commit. It copies, at that commit:

- `live/root.hcl`, unchanged. It derives each leaf's state key from the leaf's
  path under `live/`, and the state bucket from the account id and region, so
  the same paths keep the same state.
- `live/aws/cloud.hcl`, unchanged.
- `live/_envcommon/aws/org-*.hcl`, with each `terraform.source` pointing at
  this repository:

      terraform {
        source = "git::https://github.com/nanohype/landing-zone.git//components/aws/org-scp?ref=<commit>"
      }

- `live/aws/management/`, with the estate's values set in its leaves. The
  account id goes in `account.hcl`, or stays out of that repository too:
  `root.hcl` reads `TERRAGRUNT_ACCOUNT_ID` first.

## Applying

By hand, in the management repository, with the management account's own
credentials, in the saved-plan form:

    cd live/aws/management/us-east-1/org/<component>
    plan_file="$(mktemp -d)/plan.tfplan"
    terragrunt run -- plan -input=false -out="$plan_file"
    terragrunt run -- apply -input=false "$plan_file"

The plan file sits outside the leaf: terragrunt runs tofu in its cache
directory, and a saved plan holds every value in plain text.

To take a newer version of a component, read what changed in it here
(`git diff <old>..<new> -- components/aws/<component>`), then move the `?ref=`
in that component's envcommon file to the new commit. Copy `live/root.hcl` and
`live/aws/cloud.hcl` again when either changed between the two commits.

## What this tree is for

It wires each org component the way the management repository does, with the
values that name the estate left empty: `guardrail_targets`, `member_accounts`,
`ram_principals` and `account_assignments`. CI renders every leaf here and
checks that each is given the inputs its component requires, so a component
change that would break that wiring fails here first.
`scripts/check-production-alert-recipients.py` also holds the alerting leaves
here to naming their recipients, as the management repository's copies must.
