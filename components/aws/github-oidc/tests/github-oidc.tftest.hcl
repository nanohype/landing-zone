# Unit tests for github-oidc — the trust anchor that lets GitHub Actions workflows
# assume an AWS role via OIDC. The single load-bearing control here is the trust
# policy on aws_iam_role.deploy: it is the ONLY thing standing between "our CI in
# our repos" and "any GitHub Actions token on the entire internet". A silent
# regression that widens the `sub` claim to `*` / `repo:*/*`, drops the `aud`
# check, or points the Federated principal at anything but the GitHub OIDC provider
# is a straight-line CI-auth escalation: a fork or an unrelated repo could mint
# credentials for this account. These tests pin every clause of that trust doc.
#
# PROVIDER STRATEGY B: the trust policy is rendered by
# data.aws_iam_policy_document.trust. A mock_provider would mangle that data source
# into a non-JSON placeholder, so we use a REAL credential-less AWS provider (no
# account, no network — all skip_* flags on) so aws_iam_policy_document renders
# locally for real, and override_data ONLY the API-backed OIDC-provider read
# (aws_iam_openid_connect_provider) so the account-qualified provider ARN
# resolves without STS. create_oidc_provider = false routes the provider ARN
# through the overridable data source (the create=true path yields an unknown ARN
# at plan time). Every assertion below decodes aws_iam_role.deploy[0].assume_role_policy
# — the actual rendered, wired-up trust JSON — never an override'd stub value.

provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

# API-backed read, replaced so no STS/IAM call happens at plan. This is an input
# to the trust doc, not the thing under assertion — the component's routing of it
# into the policy is what we test.
override_data {
  target = data.aws_iam_openid_connect_provider.github
  values = {
    arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  }
}

# The account id the permissions boundary builds its own ARN and the protected
# role ARNs from (data.aws_caller_identity, read only when
# create_permissions_boundary is set). Replaced for the same reason as above.
override_data {
  target = data.aws_caller_identity.current
  values = {
    account_id = "123456789012"
  }
}

variables {
  environment          = "development"
  account_environments = ["development"]
  region               = "us-east-1"
  team                 = "platform"
  github_org           = "nanohype"
  github_repos         = ["landing-zone", "rackctl"]
  create_oidc_provider = false
}

# INVARIANT 1: the trust is scoped to the configured repos AND to the allowed
# subject claims via a StringLike on the `sub` claim — exactly
# repo:<org>/<repo>:<claim> for the cartesian product, and NOTHING else. This is THE
# control. The default claim set is the four GitHub Environments deploy.yml,
# destroy.yml and e2e.yml declare; a widened sub ("environment:*", which also
# admits the any-branch plan environment, a tag ref, a bare ":*", "*", or
# "repo:*/*") lets an untrusted branch / tag / pull_request / repo assume the role.
# Asserted structurally: find the AssumeRoleWithWebIdentity statement and compare
# the whole sub set.
run "trust_sub_scoped_to_configured_repos_and_claims" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
        ])) == toset([
        "repo:nanohype/landing-zone:environment:development",
        "repo:nanohype/landing-zone:environment:staging",
        "repo:nanohype/landing-zone:environment:production",
        "repo:nanohype/landing-zone:environment:e2e",
        "repo:nanohype/rackctl:environment:development",
        "repo:nanohype/rackctl:environment:staging",
        "repo:nanohype/rackctl:environment:production",
        "repo:nanohype/rackctl:environment:e2e",
      ])
    ]) == 1
    error_message = "trust sub must StringLike-pin exactly repo:nanohype/{landing-zone,rackctl}:environment:{development,staging,production,e2e}; any other set (dropped/added/widened repo or claim) is a CI-auth boundary change"
  }

  # Belt-and-suspenders on the escalation itself: no statement's sub may contain a
  # bare "*", the cross-org/repo wildcard "repo:*/*", the broad per-repo ":*", a
  # pull_request context (an untrusted PR must never assume a deploy role), any
  # wildcard at all in the default set, or a tag ref.
  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      length([
        for sub in flatten([try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])]) :
        sub if sub == "*" || sub == "repo:*/*"
        || can(regex("^repo:[^:]+/[^:]+:\\*$", sub)) # bare per-repo :* (claim is a lone wildcard)
        || endswith(sub, ":pull_request")
        || strcontains(sub, "*") || strcontains(sub, "?")
        || strcontains(sub, ":ref:refs/tags/")
      ]) == 0
    ])
    error_message = "the default trust sub must never contain \"*\", \"repo:*/*\", a bare per-repo \":*\", a \":pull_request\" context, any wildcard, or a tag ref — each re-opens the deploy role to workflows that are not the gated deploy/destroy/e2e jobs"
  }
}

# INVARIANT 1b: the claim set is variable-driven, not hardcoded. Narrowing to a
# single environment must produce exactly that sub set — proving allowed_subject_claims
# actually drives the trust rather than a coincidentally-correct default.
run "trust_sub_honors_allowed_subject_claims" {
  command = plan

  variables {
    github_repos           = ["landing-zone"]
    allowed_subject_claims = ["environment:production"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
      ])) == toset(["repo:nanohype/landing-zone:environment:production"])
    ]) == 1
    error_message = "narrowing allowed_subject_claims to [environment:production] must scope the trust sub to exactly that subject"
  }
}

# INVARIANT 2: the audience is pinned (StringEquals aud == sts.amazonaws.com) and
# the Federated principal is the GitHub OIDC provider, with Effect=Allow on
# sts:AssumeRoleWithWebIdentity only. Dropping aud lets tokens minted for a
# different audience through; repointing the principal (type AWS, or a "*"
# identifier) breaks the federation anchor entirely.
run "trust_aud_pinned_and_federated_principal" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      s if try(s.Condition.StringEquals["token.actions.githubusercontent.com:aud"], "") == "sts.amazonaws.com"
    ]) == 1
    error_message = "trust must StringEquals-pin the aud claim to sts.amazonaws.com exactly once"
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      s if try(s.Principal.Federated, "") == "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
      && try(s.Effect, "") == "Allow"
      && try(s.Action, "") == "sts:AssumeRoleWithWebIdentity"
    ]) == 1
    error_message = "trust must Allow sts:AssumeRoleWithWebIdentity for a Federated principal that is the GitHub OIDC provider ARN — not principal type AWS, not a wildcard identifier"
  }
}

# INVARIANT 3 (guardrail): github_repos is validated non-empty. An empty list
# renders an empty sub condition, which AWS silently DROPS — leaving only the aud
# check and making the role assumable by ANY GitHub Actions workflow. The variable
# validation is the enforcement point; this run proves it rejects [].
run "empty_github_repos_rejected" {
  command = plan

  variables {
    github_repos = []
  }

  expect_failures = [
    var.github_repos,
  ]
}

# INVARIANT 3b (guardrail): allowed_subject_claims is validated non-empty for the
# same reason — an empty claim set renders an empty sub condition, which AWS drops,
# leaving only the aud check and making the role assumable by any GitHub Actions
# workflow. The variable validation is the enforcement point; this proves it rejects [].
run "empty_allowed_subject_claims_rejected" {
  command = plan

  variables {
    allowed_subject_claims = []
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

# INVARIANT 3c (guardrail): allowed_subject_claims is an ALLOWLIST — every entry
# must be an exact "environment:<name>" claim with no StringLike wildcard. A
# wildcard admits any environment name a branch's workflow declares, and GitHub
# creates that environment, unprotected, the first time a workflow names it, so
# "environment:prod*" is as open as "environment:*". A pull_request or ref: claim
# is held by anyone who can open that pull request or push that ref. And
# "environment:plan", which ci.yml's PR plan job and drift.yml declare from any
# branch, is refused in every letter case (GitHub environment names are
# case-insensitive). Each run below is one way back in; the validation must
# reject them all — including when the bad claim sits beside a good one.
run "plan_environment_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:production", "environment:plan"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "plan_environment_claim_other_case_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:Plan"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "drift_environment_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:staging", "environment:drift"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "drift_environment_claim_other_case_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:DRIFT"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "environment_wildcard_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:*"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "environment_prefix_wildcard_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:production", "environment:prod*"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "bare_wildcard_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["*"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "partial_wildcard_claim_covering_plan_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["environment:pla?"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "pull_request_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["pull_request"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "tag_ref_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["ref:refs/tags/*"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

run "exact_branch_ref_claim_rejected" {
  command = plan

  variables {
    allowed_subject_claims = ["ref:refs/heads/main"]
  }

  expect_failures = [
    var.allowed_subject_claims,
  ]
}

# INVARIANT 3d (guardrail): github_repos and github_org are literal names. Each
# lands verbatim in the StringLike sub, so "landing-zone*" renders
# repo:<org>/landing-zone*:<claim>, which matches
# repo:<org>/landing-zone:environment:plan whatever allowed_subject_claims holds —
# a bypass of every claim check above.
run "wildcard_github_repo_rejected" {
  command = plan

  variables {
    github_repos           = ["landing-zone*"]
    allowed_subject_claims = ["environment:production"]
  }

  expect_failures = [
    var.github_repos,
  ]
}

run "wildcard_github_org_rejected" {
  command = plan

  variables {
    github_org = "nano*"
  }

  expect_failures = [
    var.github_org,
  ]
}

# INVARIANT 3e (precision): the guard refuses wildcards, non-environment claims
# and the plan environment — not every claim near them. An exact environment name
# containing a regex metacharacter ("pl.n"), one that merely starts with "plan"
# ("planning"), and an ordinary exact name are accepted and rendered as given.
# Without this, the validation could reject everything and the rejection runs
# above would still pass.
run "exact_environment_claims_accepted" {
  command = plan

  variables {
    github_repos           = ["landing-zone"]
    allowed_subject_claims = ["environment:prod", "environment:pl.n", "environment:planning"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
        ])) == toset([
        "repo:nanohype/landing-zone:environment:prod",
        "repo:nanohype/landing-zone:environment:pl.n",
        "repo:nanohype/landing-zone:environment:planning",
      ])
    ]) == 1
    error_message = "exact environment claims other than plan must be accepted and rendered as given"
  }
}

# ─────────────────────────── plan role ───────────────────────────
#
# The plan role is the credential the CI plan matrix assumes on pull requests.
# Its trust is the whole control: the matrix runs on `pull_request`, a context the
# DEPLOY role deliberately refuses because that role can provision and destroy EKS
# and IAM. These assertions pin the two properties that keep the separation real —
# the plan role never trusts a pull_request/branch/wildcard claim, and widening it
# never silently widens the deploy role (or vice versa).

run "plan_role_trusts_only_the_environment_claim" {
  command = plan

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      contains(
        tolist(try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])),
        "repo:nanohype/landing-zone:environment:plan"
      )
    ])
    error_message = "the plan role's trust must scope sub to repo:nanohype/landing-zone:environment:plan — a GitHub Environment, which can carry required reviewers"
  }
}

run "plan_role_never_trusts_pull_request_or_a_bare_branch" {
  command = plan

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      alltrue([
        for sub in tolist(try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])) :
        !endswith(sub, ":pull_request") && !strcontains(sub, ":ref:refs/heads/") && sub != "*" && !endswith(sub, ":*")
      ])
    ])
    error_message = "the plan role must NOT trust :pull_request, a bare branch ref, or a wildcard sub — on a public repo any of those hands an AWS credential to an arbitrary PR"
  }
}

run "plan_role_is_read_only" {
  command = plan

  assert {
    condition     = contains(var.plan_managed_policy_arns, "arn:aws:iam::aws:policy/ReadOnlyAccess")
    error_message = "the plan role must carry ReadOnlyAccess — a plan reads, it does not write"
  }

  assert {
    condition = alltrue([
      for a in var.plan_managed_policy_arns :
      !strcontains(a, "AdministratorAccess") && !strcontains(a, "PowerUserAccess")
    ])
    error_message = "the plan role must not carry AdministratorAccess or PowerUserAccess — the point of a separate plan role is that a pull-request-reachable credential cannot write"
  }
}

# ReadOnlyAccess reaches every S3 object in the account, and an account can hold its
# owner's mail and site beside this platform. A plan reads no object but state, so
# the role is denied every object outside this account's state bucket. The ARN is
# built from the account at apply, so no bucket is named in this repository.
run "plan_role_reads_no_object_but_state" {
  command = plan

  assert {
    condition = (
      aws_iam_role_policy.plan_object_reads[0].role == var.plan_role_name &&
      length(jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement) == 1
    )
    error_message = "the plan role must carry its object-read policy, with exactly one statement"
  }

  assert {
    condition = (
      jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].Effect == "Deny" &&
      jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].Action == "s3:GetObject*" &&
      jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].NotResource == "arn:aws:s3:::123456789012-*-tfstate/*" &&
      !can(jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].Resource) &&
      !can(jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].Condition)
    )
    error_message = "the plan role must be denied s3:GetObject* on every object outside this account's state buckets (<account>-<region>-tfstate, in any region), with no condition that could lift it"
  }
}

# The drift plan role in an account holding staging or production reads every
# environment's state there, and nothing else.
run "a_drift_plan_role_reads_no_object_but_state" {
  command = plan

  variables {
    environment                 = "staging"
    account_environments        = ["staging"]
    github_repos                = ["landing-zone"]
    allowed_subject_claims      = ["environment:staging"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.plan_object_reads[0].policy).Statement[0].NotResource == "arn:aws:s3:::123456789012-*-tfstate/*"
    error_message = "a drift plan role must be denied every object outside this account's state buckets, as the development one is"
  }
}

run "no_plan_role_carries_no_object_read_deny" {
  command = plan

  variables {
    create_plan_role = false
  }

  assert {
    condition     = length(aws_iam_role_policy.plan_object_reads) == 0
    error_message = "with no plan role there is nothing to hold, and no object-read policy"
  }
}

run "deploy_role_trust_is_unchanged_by_the_plan_role" {
  command = plan

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      alltrue([
        for sub in tolist(try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])) :
        !strcontains(sub, "environment:plan")
      ])
    ])
    error_message = "the deploy role must not have acquired the plan role's environment claim — the two roles exist to keep those trust surfaces separate"
  }
}

# ───────────────────── plan role: exact-environment allowlist ─────────────────────
#
# plan_allowed_subject_claims carries the same allowlist as allowed_subject_claims:
# every entry an exact "environment:<name>". The plan role reads every object in
# its account, state included, so a wildcard environment (which GitHub creates,
# unprotected, the first time a workflow names it), a pull_request claim or a ref:
# claim would hand that read to whoever can open the pull request, push the ref or
# invent the environment. Each run is one way back in; the validation must refuse
# them all, including beside a valid claim.

run "plan_bare_wildcard_claim_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = ["*"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "plan_environment_wildcard_claim_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = ["environment:plan", "environment:*"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "plan_partial_wildcard_claim_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = ["environment:pla?"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "plan_pull_request_claim_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = ["environment:plan", "pull_request"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "plan_branch_ref_claim_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = ["ref:refs/heads/main"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "plan_empty_claims_rejected" {
  command = plan

  variables {
    plan_allowed_subject_claims = []
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

# ─────────────────── plan role: the claim follows the account ───────────────────
#
# A plan role in an account holding staging or production reads that account's
# one state bucket, every environment's state included, so it trusts exactly
# environment:drift (drift.yml, main-only) from landing-zone alone, and never
# environment:plan (ci.yml's PR plan job, any branch). The validation reads
# var.account_environments — every environment the account holds, which
# live/_envcommon/aws/github-oidc.hcl computes from the tree — not the leaf's
# own directory, so a leaf in the development directory of the network or
# backup account is held to the production rule. Every arm is pinned here, with
# the rendered trust asserted on each accepted arm.

run "development_plan_role_trusts_the_plan_environment" {
  command = plan

  variables {
    environment          = "development"
    account_environments = ["development"]
    github_repos         = ["landing-zone"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
      ])) == toset(["repo:nanohype/landing-zone:environment:plan"])
    ]) == 1
    error_message = "the development plan role must trust exactly repo:nanohype/landing-zone:environment:plan by default"
  }
}

run "staging_plan_role_trusts_exactly_the_drift_environment" {
  command = plan

  variables {
    environment                 = "staging"
    account_environments        = ["staging"]
    github_repos                = ["landing-zone"]
    allowed_subject_claims      = ["environment:staging"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
      ])) == toset(["repo:nanohype/landing-zone:environment:drift"])
    ]) == 1
    error_message = "a staging plan role must trust exactly repo:nanohype/landing-zone:environment:drift"
  }
}

run "production_plan_role_trusts_exactly_the_drift_environment" {
  command = plan

  variables {
    environment                 = "production"
    account_environments        = ["production"]
    github_repos                = ["landing-zone"]
    allowed_subject_claims      = ["environment:production"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
      ])) == toset(["repo:nanohype/landing-zone:environment:drift"])
    ]) == 1
    error_message = "a production plan role must trust exactly repo:nanohype/landing-zone:environment:drift"
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.deploy[0].assume_role_policy).Statement :
      alltrue([
        for sub in flatten([try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])]) :
        !strcontains(sub, "environment:drift")
      ])
    ])
    error_message = "the deploy role must not acquire the plan role's drift claim"
  }
}

# The shared-account case: a leaf in the DEVELOPMENT directory of an account that
# also holds staging and production (network, backup) is held to the drift rule,
# because the role it creates reads the same account-wide state bucket.
run "development_directory_of_a_shared_account_trusts_exactly_the_drift_environment" {
  command = plan

  variables {
    environment                 = "development"
    account_environments        = ["development", "hub", "production", "staging"]
    github_repos                = ["landing-zone"]
    allowed_subject_claims      = ["environment:development"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.plan[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
      ])) == toset(["repo:nanohype/landing-zone:environment:drift"])
    ]) == 1
    error_message = "a plan role in an account holding production must trust exactly repo:nanohype/landing-zone:environment:drift, whichever environment directory its leaf sits in"
  }
}

run "development_directory_of_a_shared_account_with_the_default_plan_claim_rejected" {
  command = plan

  variables {
    environment          = "development"
    account_environments = ["development", "hub", "production", "staging"]
    github_repos         = ["landing-zone"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "hub_directory_of_a_shared_account_with_the_plan_claim_rejected" {
  command = plan

  variables {
    environment                 = "hub"
    account_environments        = ["development", "hub", "production", "staging"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:plan"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

# The default ["environment:plan"] left in place by a production leaf is the copy
# of the development pattern this validation exists to stop.
run "production_plan_role_with_the_default_plan_claim_rejected" {
  command = plan

  variables {
    environment          = "production"
    account_environments = ["production"]
    github_repos         = ["landing-zone"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "staging_plan_role_with_the_plan_claim_rejected" {
  command = plan

  variables {
    environment                 = "staging"
    account_environments        = ["staging"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:plan"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "staging_plan_role_with_the_plan_claim_beside_drift_rejected" {
  command = plan

  variables {
    environment                 = "staging"
    account_environments        = ["staging"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:drift", "environment:Plan"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "production_plan_role_with_another_environment_rejected" {
  command = plan

  variables {
    environment                 = "production"
    account_environments        = ["production"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:production"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

run "production_plan_role_with_a_differently_cased_drift_rejected" {
  command = plan

  variables {
    environment                 = "production"
    account_environments        = ["production"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:Drift"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

# The drift trust is safe because landing-zone's drift environment is main-only.
# Any other listed repo would get repo:<org>/<repo>:environment:drift, and in that
# repo a workflow on any branch that names the environment creates it unprotected.
run "production_plan_role_trusting_a_second_repo_rejected" {
  command = plan

  variables {
    environment                 = "production"
    account_environments        = ["production"]
    github_repos                = ["landing-zone", "rackctl"]
    allowed_subject_claims      = ["environment:production"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  expect_failures = [
    var.github_repos,
  ]
}

run "staging_plan_role_trusting_another_repo_only_rejected" {
  command = plan

  variables {
    environment                 = "staging"
    account_environments        = ["staging"]
    github_repos                = ["rackctl"]
    allowed_subject_claims      = ["environment:staging"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  expect_failures = [
    var.github_repos,
  ]
}

# A deploy role for other repos in a production account is still possible: the
# repo restriction binds the plan role only.
run "production_leaf_without_a_plan_role_may_list_other_repos" {
  command = plan

  variables {
    environment            = "production"
    account_environments   = ["production"]
    github_repos           = ["landing-zone", "rackctl"]
    allowed_subject_claims = ["environment:production"]
    create_plan_role       = false
  }

  assert {
    condition     = length(aws_iam_role.plan) == 0 && length(aws_iam_role.deploy) == 1
    error_message = "with create_plan_role false, a production leaf may list other repos for its deploy role"
  }
}

run "development_plan_role_with_the_drift_claim_rejected" {
  command = plan

  variables {
    environment                 = "development"
    account_environments        = ["development"]
    plan_allowed_subject_claims = ["environment:plan", "environment:drift"]
  }

  expect_failures = [
    var.plan_allowed_subject_claims,
  ]
}

# The management, fleet and shared-services accounts hold neither development
# alone nor staging or production. No workflow plans them, so they get no plan
# role at all, whatever claim is offered.
run "hub_account_plan_role_rejected" {
  command = plan

  variables {
    environment          = "hub"
    account_environments = ["hub"]
  }

  expect_failures = [
    var.create_plan_role,
  ]
}

run "org_account_plan_role_with_an_invented_environment_rejected" {
  command = plan

  variables {
    environment                 = "org"
    account_environments        = ["org"]
    plan_allowed_subject_claims = ["environment:org-plan"]
  }

  expect_failures = [
    var.create_plan_role,
  ]
}

run "shared_account_plan_role_with_the_drift_claim_rejected" {
  command = plan

  variables {
    environment                 = "shared"
    account_environments        = ["shared"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  expect_failures = [
    var.create_plan_role,
  ]
}

run "hub_account_without_a_plan_role_accepted" {
  command = plan

  variables {
    environment          = "hub"
    account_environments = ["hub"]
    create_plan_role     = false
  }

  assert {
    condition     = length(aws_iam_role.plan) == 0
    error_message = "a hub account leaf with create_plan_role false must plan without a plan role"
  }
}

# The environment rules bind the plan role only. A production leaf that creates
# no plan role (the ECR Public pull leaf's shape) is not refused for the unused
# default claim.
run "production_leaf_without_a_plan_role_accepts_the_unused_default" {
  command = plan

  variables {
    environment            = "production"
    account_environments   = ["production"]
    allowed_subject_claims = ["environment:production"]
    create_plan_role       = false
  }

  assert {
    condition     = length(aws_iam_role.plan) == 0 && length(aws_iam_role.deploy) == 1
    error_message = "with create_plan_role false, a production leaf must plan without a plan role"
  }
}

# ─────────────────── environment and account_environments vocabulary ───────────────────
#
# The rules above are keyed on exact names. A misspelt environment, or an account
# list naming one, would fall outside every rule, so both are held to env.hcl's
# vocabulary, and the leaf's environment must be one its account holds.

run "capitalised_environment_rejected" {
  command = plan

  variables {
    environment                 = "Staging"
    account_environments        = ["development"]
    plan_allowed_subject_claims = ["environment:production"]
  }

  expect_failures = [
    var.environment,
  ]
}

run "abbreviated_account_environment_rejected" {
  command = plan

  variables {
    environment                 = "production"
    account_environments        = ["prod", "production"]
    github_repos                = ["landing-zone"]
    plan_allowed_subject_claims = ["environment:drift"]
  }

  expect_failures = [
    var.account_environments,
  ]
}

run "empty_account_environments_rejected" {
  command = plan

  variables {
    account_environments = []
  }

  expect_failures = [
    var.account_environments,
  ]
}

run "account_environments_missing_the_leaf_environment_rejected" {
  command = plan

  variables {
    environment          = "production"
    account_environments = ["development"]
  }

  expect_failures = [
    var.account_environments,
  ]
}

# ─────────────────────────── ECR Public pull role ───────────────────────────
#
# The pull role is the one role here that trusts pull_request. What keeps that
# safe is its permission set: an ECR Public authorization token reads public
# repositories and nothing else. These assertions pin both halves — the exact
# subjects it trusts, and the exact two actions it holds — plus the guardrails
# that keep an empty or wildcard claim set from reaching AWS, and the default
# that leaves the role absent until a leaf asks for it.

run "ecr_public_pull_role_absent_by_default" {
  command = plan

  assert {
    condition     = length(aws_iam_role.ecr_public_pull) == 0 && length(aws_iam_role_policy.ecr_public_pull) == 0
    error_message = "the ECR Public pull role must not exist unless create_ecr_public_pull_role is set"
  }
}

run "ecr_public_pull_trust_subjects_are_exact" {
  command = plan

  variables {
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.ecr_public_pull[0].assume_role_policy).Statement :
      s if toset(flatten([
        try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])
        ])) == toset([
        "repo:nanohype/eks-gitops:pull_request",
        "repo:nanohype/eks-gitops:ref:refs/heads/main",
      ])
    ]) == 1
    error_message = "the pull role's sub must StringLike-pin exactly repo:nanohype/eks-gitops:{pull_request,ref:refs/heads/main}"
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.ecr_public_pull[0].assume_role_policy).Statement :
      alltrue([
        for sub in flatten([try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], [])]) :
        sub != "*" && sub != "repo:*/*" && !can(regex("^repo:[^:]+/[^:]+:\\*$", sub))
      ])
    ])
    error_message = "the pull role's sub must never contain \"*\", \"repo:*/*\", or a bare per-repo \":*\""
  }

  assert {
    condition = length([
      for s in jsondecode(aws_iam_role.ecr_public_pull[0].assume_role_policy).Statement :
      s if try(s.Condition.StringEquals["token.actions.githubusercontent.com:aud"], "") == "sts.amazonaws.com"
      && try(s.Principal.Federated, "") == "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
      && try(s.Action, "") == "sts:AssumeRoleWithWebIdentity"
      && try(s.Effect, "") == "Allow"
    ]) == 1
    error_message = "the pull role must Allow sts:AssumeRoleWithWebIdentity for the GitHub OIDC provider with aud pinned to sts.amazonaws.com"
  }
}

run "ecr_public_pull_policy_holds_exactly_the_token_actions" {
  command = plan

  variables {
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
  }

  assert {
    condition = toset(flatten([
      for s in jsondecode(aws_iam_role_policy.ecr_public_pull[0].policy).Statement : flatten([s.Action])
    ])) == toset(["ecr-public:GetAuthorizationToken", "sts:GetServiceBearerToken"])
    error_message = "the pull role's policy must grant exactly ecr-public:GetAuthorizationToken and sts:GetServiceBearerToken — any other action widens a pull_request-reachable credential"
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.ecr_public_pull[0].policy).Statement :
      s.Effect == "Allow"
    ])
    error_message = "the pull role's policy must hold Allow statements only"
  }
}

run "ecr_public_pull_only_leaf_creates_no_other_role" {
  command = plan

  variables {
    create_deploy_role          = false
    create_plan_role            = false
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
  }

  assert {
    condition     = length(aws_iam_role.deploy) == 0 && length(aws_iam_role.plan) == 0 && length(aws_iam_role.ecr_public_pull) == 1
    error_message = "with the deploy and plan roles switched off, the component must plan the pull role alone"
  }

  assert {
    condition     = output.deploy_role_arn == null && output.plan_role_arn == null
    error_message = "the deploy and plan role outputs must be null when those roles are not created"
  }
}

run "ecr_public_pull_empty_repos_rejected" {
  command = plan

  variables {
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = []
  }

  expect_failures = [
    var.ecr_public_pull_repos,
  ]
}

run "ecr_public_pull_bare_wildcard_claim_rejected" {
  command = plan

  variables {
    create_ecr_public_pull_role    = true
    ecr_public_pull_repos          = ["eks-gitops"]
    ecr_public_pull_subject_claims = ["*"]
  }

  expect_failures = [
    var.ecr_public_pull_subject_claims,
  ]
}

# ─────────────────────────── permissions boundary ───────────────────────────
#
# The workload-development deploy role carries AdministratorAccess, and what
# keeps that from being "every development job owns the account's CI trust" is
# the boundary this component creates. These runs pin the four things that make
# it a ceiling rather than a label: it is on every role the leaf creates (by the
# exact ARN the policy is created under), it allows everything so the attached policies stay
# the grant, every deny statement is present with its exact actions and
# resources, and AdministratorAccess or IAMFullAccess without a boundary does
# not plan at all. Each deny's action set is pinned exactly rather than as a
# floor: dropping one verb from a statement is the regression these exist to
# catch. They also pin what the boundary must NOT deny, since a deploy.yml run
# that plans this leaf rewrites its per-commit Revision tag, and a
# managed-monitoring apply reads Organizations as the caller. The boundary
# policy is decoded from the rendered aws_iam_policy_document, the same JSON
# aws_iam_policy.boundary is created with.

run "no_boundary_by_default" {
  command = plan

  assert {
    condition     = length(aws_iam_policy.boundary) == 0
    error_message = "no boundary policy may be created unless create_permissions_boundary is set"
  }

  assert {
    condition     = aws_iam_role.deploy[0].permissions_boundary == null && aws_iam_role.plan[0].permissions_boundary == null
    error_message = "with no boundary input, neither role may carry a boundary"
  }

  assert {
    condition     = output.permissions_boundary_arn == null
    error_message = "permissions_boundary_arn must be null when the roles carry no boundary"
  }
}

run "administrator_access_with_the_created_boundary" {
  command = plan

  variables {
    managed_policy_arns         = ["arn:aws:iam::aws:policy/AdministratorAccess"]
    create_permissions_boundary = true
  }

  assert {
    condition     = aws_iam_policy.boundary[0].name == "github-actions-boundary" && aws_iam_policy.boundary[0].path == "/"
    error_message = "the boundary must be created as github-actions-boundary at path \"/\", the ARN the roles name"
  }

  assert {
    condition     = aws_iam_role.deploy[0].permissions_boundary == "arn:aws:iam::123456789012:policy/github-actions-boundary"
    error_message = "the deploy role must carry the boundary this component creates"
  }

  assert {
    condition     = aws_iam_role.plan[0].permissions_boundary == "arn:aws:iam::123456789012:policy/github-actions-boundary"
    error_message = "the plan role must carry the same boundary as the deploy role"
  }

  assert {
    condition     = output.permissions_boundary_arn == "arn:aws:iam::123456789012:policy/github-actions-boundary"
    error_message = "permissions_boundary_arn must report the boundary the roles carry"
  }

  assert {
    condition     = toset(keys(aws_iam_role_policy_attachment.deploy)) == toset(["arn:aws:iam::aws:policy/AdministratorAccess"])
    error_message = "the deploy role must carry exactly the managed policies the leaf lists"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.boundary[0].policy) == jsondecode(data.aws_iam_policy_document.boundary[0].json)
    error_message = "the boundary policy must be created from the rendered boundary document these runs decode"
  }

  assert {
    condition     = aws_iam_role.deploy[0].tags["Component"] == "github-oidc" && aws_iam_role.plan[0].tags["Component"] == "github-oidc"
    error_message = "both roles must carry Component = github-oidc, the tag ProtectEveryGithubOidcRole keys on"
  }

  # name and description are ForceNew, and AWS refuses to delete a policy in use
  # as a boundary, so a reworded description plans a replacement that fails.
  assert {
    condition     = aws_iam_policy.boundary[0].description == "Permissions boundary on the GitHub Actions deploy and plan roles (github-oidc component)"
    error_message = "the boundary's description is ForceNew and the policy cannot be deleted while both roles use it: changing it plans a destroy-then-create that fails part way (see the comment on aws_iam_policy.boundary)"
  }

  # A boundary with no protected_resources_parameter warns, by design.
  expect_failures = [check.protected_resources]
}

run "boundary_allows_what_the_policies_grant_and_denies_the_rest" {
  command = plan

  variables {
    managed_policy_arns         = ["arn:aws:iam::aws:policy/AdministratorAccess"]
    create_permissions_boundary = true
  }

  # The one Allow is everything, so AdministratorAccess on the deploy role and
  # ReadOnlyAccess on the plan role stay the effective grants.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Effect == "Allow"
    ]) == 1
    error_message = "the boundary must carry exactly one Allow statement"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Effect == "Allow" && flatten([s.Action]) == ["*"] && flatten([s.Resource]) == ["*"] && try(s.Condition, null) == null
    ]) == 1
    error_message = "the boundary's Allow must be an unconditional Action \"*\" on Resource \"*\": anything narrower silently caps AdministratorAccess or ReadOnlyAccess"
  }

  assert {
    condition = toset([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s.Sid if s.Effect == "Deny"
      ]) == toset([
      "ProtectThisBoundary",
      "ProtectTheseCiRoles",
      "ProtectEveryGithubOidcRole",
      "ProtectTheComponentTag",
      "ProtectTheGithubOidcProvider",
      "DenyStrippingABoundary",
      "DenyLeavingThisBoundary",
      "DenyOrganizationAndAccountWrites",
      "DenyDisablingSecurityServices",
      "LeaveInboundMailAlone",
      "NoS3AccessPoints",
      "LeaveTheDomainRegistrationAlone",
    ])
    error_message = "the boundary must carry exactly the twelve deny statements main.tf documents, with none of the protected-resource denies while no parameter names any"
  }

  # A request through an S3 access point is authorized against the access
  # point's ARN, which no bucket deny names; and the registrar can repoint a
  # whole domain. Both are refused in every account.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "NoS3AccessPoints" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] && try(s.Condition, null) == null &&
      toset(flatten([s.Action])) == toset(["s3:CreateAccessPoint*", "s3:CreateMultiRegionAccessPoint", "s3:PutAccessPointPolicy*", "s3:PutMultiRegionAccessPointPolicy"])
    ]) == 1
    error_message = "NoS3AccessPoints must deny creating an S3 access point or a multi-Region one and setting either's policy, unconditionally"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveTheDomainRegistrationAlone" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] && try(s.Condition, null) == null &&
      toset(flatten([s.Action])) == toset([
        "route53domains:DeleteDomain",
        "route53domains:DisableDomainTransferLock",
        "route53domains:PushDomain",
        "route53domains:RetrieveDomainAuthCode",
        "route53domains:TransferDomain*",
        "route53domains:UpdateDomainContact*",
        "route53domains:UpdateDomainNameservers",
      ])
    ]) == 1
    error_message = "LeaveTheDomainRegistrationAlone must deny nameserver, contact and transfer changes, the auth code, lifting the transfer lock, a push and a delete, unconditionally"
  }

  # Inbound mail, in any account: nothing here manages SES receiving.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveInboundMailAlone" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] && try(s.Condition, null) == null &&
      toset(flatten([s.Action])) == toset([
        "ses:CloneReceiptRuleSet",
        "ses:CreateReceiptFilter",
        "ses:CreateReceiptRule",
        "ses:CreateReceiptRuleSet",
        "ses:DeleteReceiptFilter",
        "ses:DeleteReceiptRule",
        "ses:DeleteReceiptRuleSet",
        "ses:ReorderReceiptRuleSet",
        "ses:SetActiveReceiptRuleSet",
        "ses:SetReceiptRulePosition",
        "ses:UpdateReceiptRule",
      ])
    ]) == 1
    error_message = "LeaveInboundMailAlone must deny every SES receipt rule, rule set and receipt filter change, unconditionally"
  }

  # 1. Its own definition.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectThisBoundary" && s.Effect == "Deny" &&
      flatten([s.Resource]) == ["arn:aws:iam::123456789012:policy/github-actions-boundary"] &&
      toset(flatten([s.Action])) == toset(["iam:CreatePolicyVersion", "iam:DeletePolicyVersion", "iam:SetDefaultPolicyVersion", "iam:DeletePolicy"])
    ]) == 1
    error_message = "ProtectThisBoundary must deny exactly CreatePolicyVersion, DeletePolicyVersion, SetDefaultPolicyVersion and DeletePolicy on the boundary's own ARN"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectTheseCiRoles" && s.Effect == "Deny" &&
      toset(flatten([s.Resource])) == toset([
        "arn:aws:iam::123456789012:role/github-actions-deploy",
        "arn:aws:iam::123456789012:role/github-actions-plan",
      ]) &&
      toset(flatten([s.Action])) == toset([
        "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateRoleDescription", "iam:UpdateAssumeRolePolicy",
        "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
        "iam:PutRolePermissionsBoundary", "iam:DeleteRolePermissionsBoundary",
      ])
    ]) == 1
    error_message = "ProtectTheseCiRoles must deny exactly the trust, policy, boundary, update and delete writes on the deploy and plan roles by ARN"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectEveryGithubOidcRole" && s.Effect == "Deny" &&
      flatten([s.Resource]) == ["arn:aws:iam::123456789012:role/*"] &&
      flatten([try(s.Condition.StringEquals["aws:ResourceTag/Component"], [])]) == ["github-oidc"] &&
      toset(flatten([s.Action])) == toset([
        "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateRoleDescription", "iam:UpdateAssumeRolePolicy",
        "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
        "iam:PutRolePermissionsBoundary", "iam:DeleteRolePermissionsBoundary",
      ])
    ]) == 1
    error_message = "ProtectEveryGithubOidcRole must deny exactly the same role writes as ProtectTheseCiRoles on every role tagged Component = github-oidc (the ECR Public pull role on its own leaf included)"
  }

  # The Component tag is what puts a role in the statement above, so retagging
  # it is refused on those roles; any other key is not, because the root config
  # stamps a per-commit Revision tag a deploy.yml run rewrites.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectTheComponentTag" && s.Effect == "Deny" &&
      flatten([s.Resource]) == ["arn:aws:iam::123456789012:role/*"] &&
      toset(flatten([s.Action])) == toset(["iam:TagRole", "iam:UntagRole"]) &&
      flatten([try(s.Condition.StringEquals["aws:ResourceTag/Component"], [])]) == ["github-oidc"] &&
      flatten([try(s.Condition["ForAnyValue:StringEquals"]["aws:TagKeys"], [])]) == ["Component"]
    ]) == 1
    error_message = "ProtectTheComponentTag must deny TagRole and UntagRole on github-oidc roles exactly when the request names the Component key"
  }

  assert {
    condition = alltrue([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement :
      length(setintersection(toset(flatten([s.Action])), toset([
        "iam:TagRole", "iam:UntagRole", "iam:TagPolicy", "iam:UntagPolicy",
        "iam:TagOpenIDConnectProvider", "iam:UntagOpenIDConnectProvider",
      ]))) == 0 || flatten([try(s.Condition["ForAnyValue:StringEquals"]["aws:TagKeys"], [])]) == ["Component"]
    ])
    error_message = "no statement may deny a tag write without keying on the Component tag: the per-commit Revision default tag would fail every deploy.yml component=all run at this leaf"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectTheGithubOidcProvider" && s.Effect == "Deny" &&
      flatten([s.Resource]) == ["arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"] &&
      toset(flatten([s.Action])) == toset([
        "iam:DeleteOpenIDConnectProvider", "iam:UpdateOpenIDConnectProviderThumbprint",
        "iam:AddClientIDToOpenIDConnectProvider", "iam:RemoveClientIDFromOpenIDConnectProvider",
      ])
    ]) == 1
    error_message = "ProtectTheGithubOidcProvider must deny deleting or re-audiencing the GitHub OIDC provider the trusts name"
  }

  # 2. Shedding a ceiling.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "DenyStrippingABoundary" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] &&
      toset(flatten([s.Action])) == toset(["iam:DeleteRolePermissionsBoundary", "iam:DeleteUserPermissionsBoundary"])
    ]) == 1
    error_message = "DenyStrippingABoundary must deny both Delete*PermissionsBoundary verbs on every principal"
  }

  # 3. Stepping out.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "DenyLeavingThisBoundary" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] &&
      toset(flatten([s.Action])) == toset([
        "sts:AssumeRole", "iam:CreateUser", "iam:CreateLoginProfile", "iam:UpdateLoginProfile",
        "iam:CreateAccessKey", "iam:CreateServiceSpecificCredential",
      ])
    ]) == 1
    error_message = "DenyLeavingThisBoundary must deny exactly sts:AssumeRole and minting an IAM user, password, access key or service-specific credential"
  }

  # 4. Beyond the account, and its audit.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "DenyOrganizationAndAccountWrites" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] &&
      toset(flatten([s.Action])) == toset([
        "organizations:Accept*", "organizations:Attach*", "organizations:Cancel*", "organizations:Close*",
        "organizations:Create*", "organizations:Decline*", "organizations:Delete*", "organizations:Deregister*",
        "organizations:Detach*", "organizations:Disable*", "organizations:Enable*", "organizations:Invite*",
        "organizations:Leave*", "organizations:Move*", "organizations:Put*", "organizations:Register*",
        "organizations:Remove*", "organizations:Tag*", "organizations:Untag*", "organizations:Update*",
        "account:Accept*", "account:Close*", "account:Delete*", "account:Disable*", "account:Enable*",
        "account:Put*", "account:Start*",
      ])
    ]) == 1
    error_message = "DenyOrganizationAndAccountWrites must deny exactly the Organizations and Account write verbs main.tf lists"
  }

  # The reads stay open: an Identity Center-backed Grafana workspace
  # (managed-monitoring) calls organizations:DescribeOrganization as the caller.
  assert {
    condition = alltrue(flatten([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : [
        for a in flatten([s.Action]) :
        s.Effect != "Deny" || !can(regex("^(organizations|account):(\\*|Describe|List|Get)", a))
      ]
    ]))
    error_message = "no deny may reach an organizations: or account: read (a service-wide wildcard, Describe*, List* or Get*): managed-monitoring's Identity Center workspace reads the organization as the caller"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "DenyDisablingSecurityServices" && s.Effect == "Deny" && flatten([s.Resource]) == ["*"] &&
      length(setsubtract(toset([
        "cloudtrail:StopLogging", "cloudtrail:DeleteTrail", "guardduty:DeleteDetector",
        "config:StopConfigurationRecorder", "securityhub:DisableSecurityHub", "access-analyzer:DeleteAnalyzer",
      ]), toset(flatten([s.Action])))) == 0
    ]) == 1
    error_message = "DenyDisablingSecurityServices must deny the audit-disabling verbs org-scp's DenyDisablingSecurity carries"
  }

  # No deny may reach the actions a deploy performs on everything else: role
  # creation and policy attachment stay unconditioned outside the protected set.
  assert {
    condition = alltrue([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement :
      !(contains(flatten([s.Action]), "iam:CreateRole") || contains(flatten([s.Action]), "iam:PassRole"))
    ])
    error_message = "the boundary must not deny iam:CreateRole or iam:PassRole: the development deploy creates roles in a dozen components, most with no boundary input"
  }

  # A boundary with no protected_resources_parameter warns, by design.
  expect_failures = [check.protected_resources]
}

run "boundary_protects_only_the_roles_this_leaf_creates" {
  command = plan

  variables {
    create_plan_role            = false
    create_permissions_boundary = true
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "ProtectTheseCiRoles" && flatten([s.Resource]) == ["arn:aws:iam::123456789012:role/github-actions-deploy"]
    ]) == 1
    error_message = "a leaf without a plan role must name only its deploy role in ProtectTheseCiRoles"
  }

  # A boundary with no protected_resources_parameter warns, by design.
  expect_failures = [check.protected_resources]
}

run "administrator_access_under_a_supplied_boundary_accepted" {
  command = plan

  variables {
    managed_policy_arns      = ["arn:aws:iam::aws:policy/AdministratorAccess"]
    permissions_boundary_arn = "arn:aws:iam::123456789012:policy/estate-ci-boundary"
  }

  assert {
    condition     = length(aws_iam_policy.boundary) == 0
    error_message = "a supplied boundary must not create this component's own"
  }

  assert {
    condition = (aws_iam_role.deploy[0].permissions_boundary == "arn:aws:iam::123456789012:policy/estate-ci-boundary" &&
    aws_iam_role.plan[0].permissions_boundary == "arn:aws:iam::123456789012:policy/estate-ci-boundary")
    error_message = "a supplied permissions_boundary_arn must go on both roles"
  }
}

# The ECR Public pull role carries the same boundary as the deploy and plan
# roles: none by default, the one this component creates, or, on an ECR Public
# pull leaf, the github-oidc leaf's boundary supplied by ARN. That leaf creates
# no boundary of its own: the name is account-global.
run "ecr_public_pull_role_carries_no_boundary_by_default" {
  command = plan

  variables {
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
  }

  assert {
    condition     = aws_iam_role.ecr_public_pull[0].permissions_boundary == null
    error_message = "with no boundary input, the ECR Public pull role must carry no boundary"
  }
}

run "ecr_public_pull_role_carries_the_created_boundary" {
  command = plan

  variables {
    managed_policy_arns         = ["arn:aws:iam::aws:policy/AdministratorAccess"]
    create_permissions_boundary = true
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
  }

  assert {
    condition     = aws_iam_role.ecr_public_pull[0].permissions_boundary == "arn:aws:iam::123456789012:policy/github-actions-boundary"
    error_message = "the ECR Public pull role must carry the boundary this component creates, as the deploy and plan roles do"
  }

  # A boundary with no protected_resources_parameter warns, by design.
  expect_failures = [check.protected_resources]
}

run "ecr_public_pull_leaf_carries_the_supplied_boundary" {
  command = plan

  variables {
    create_deploy_role          = false
    create_plan_role            = false
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
    permissions_boundary_arn    = "arn:aws:iam::123456789012:policy/github-actions-boundary"
  }

  assert {
    condition     = aws_iam_role.ecr_public_pull[0].permissions_boundary == "arn:aws:iam::123456789012:policy/github-actions-boundary"
    error_message = "an ECR Public pull leaf must put the boundary it is given on its role"
  }

  assert {
    condition     = length(aws_iam_policy.boundary) == 0
    error_message = "an ECR Public pull leaf must not create a boundary of its own: the name is account-global"
  }
}

run "scoped_policies_without_a_boundary_accepted" {
  command = plan

  variables {
    managed_policy_arns = ["arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"]
  }

  assert {
    condition     = aws_iam_role.deploy[0].permissions_boundary == null
    error_message = "the AdministratorAccess rule must not require a boundary for a scoped policy set"
  }
}

run "administrator_access_without_a_boundary_rejected" {
  command = plan

  variables {
    managed_policy_arns = ["arn:aws:iam::aws:policy/AdministratorAccess"]
  }

  expect_failures = [
    var.managed_policy_arns,
  ]
}

run "iam_full_access_without_a_boundary_rejected" {
  command = plan

  variables {
    managed_policy_arns = ["arn:aws:iam::aws:policy/IAMFullAccess"]
  }

  expect_failures = [
    var.managed_policy_arns,
  ]
}

run "administrator_access_in_another_partition_without_a_boundary_rejected" {
  command = plan

  variables {
    managed_policy_arns = ["arn:aws-us-gov:iam::aws:policy/AdministratorAccess"]
  }

  expect_failures = [
    var.managed_policy_arns,
  ]
}

run "both_boundary_inputs_rejected" {
  command = plan

  variables {
    create_permissions_boundary = true
    permissions_boundary_arn    = "arn:aws:iam::123456789012:policy/estate-ci-boundary"
  }

  expect_failures = [
    var.create_permissions_boundary,
  ]
}

run "boundary_on_a_leaf_without_deploy_or_plan_role_rejected" {
  command = plan

  variables {
    create_deploy_role          = false
    create_plan_role            = false
    create_ecr_public_pull_role = true
    ecr_public_pull_repos       = ["eks-gitops"]
    create_permissions_boundary = true
  }

  expect_failures = [
    var.create_permissions_boundary,
  ]
}

# ── What else the account holds ──
#
# An account can hold its owner's mail and site beside this platform, and the
# deploy role's AdministratorAccess reaches both. The owner names them in an SSM
# String parameter, and the boundary denies every role this leaf creates every
# S3 action on the buckets, every change to the hosted zones, and every change to
# the distributions. The names come from the parameter at plan, never from this
# repository.

run "the_boundary_leaves_the_owners_resources_alone" {
  command = plan

  variables {
    managed_policy_arns           = ["arn:aws:iam::aws:policy/AdministratorAccess"]
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {
          "s3_buckets": ["example-mail", "example-site"],
          "hosted_zone_ids": ["Z0123456789ABCDEFGHIJ"],
          "cloudfront_distribution_ids": ["E1A2B3C4D5E6F7"]
        }
      JSON
    }
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveTheProtectedBucketsAlone" && s.Effect == "Deny" && flatten([s.Action]) == ["s3:*"] && try(s.Condition, null) == null &&
      toset(flatten([s.Resource])) == toset([
        "arn:aws:s3:::example-mail",
        "arn:aws:s3:::example-mail/*",
        "arn:aws:s3:::example-site",
        "arn:aws:s3:::example-site/*",
      ])
    ]) == 1
    error_message = "LeaveTheProtectedBucketsAlone must deny every S3 action on each named bucket and on its objects, unconditionally"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveTheProtectedHostedZonesAlone" && s.Effect == "Deny" && try(s.Condition, null) == null &&
      flatten([s.Resource]) == ["arn:aws:route53:::hostedzone/Z0123456789ABCDEFGHIJ"] &&
      toset(flatten([s.Action])) == toset([
        "route53:Activate*",
        "route53:Associate*",
        "route53:Change*",
        "route53:Create*",
        "route53:Deactivate*",
        "route53:Delete*",
        "route53:Disable*",
        "route53:Disassociate*",
        "route53:Enable*",
        "route53:Update*",
      ])
    ]) == 1
    error_message = "LeaveTheProtectedHostedZonesAlone must deny every change verb on each named hosted zone, unconditionally"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveTheProtectedDistributionsAlone" && s.Effect == "Deny" && try(s.Condition, null) == null &&
      flatten([s.Resource]) == ["arn:aws:cloudfront::123456789012:distribution/E1A2B3C4D5E6F7"] &&
      toset(flatten([s.Action])) == toset([
        "cloudfront:Associate*",
        "cloudfront:Copy*",
        "cloudfront:Create*",
        "cloudfront:Delete*",
        "cloudfront:Disassociate*",
        "cloudfront:Tag*",
        "cloudfront:Untag*",
        "cloudfront:Update*",
      ])
    ]) == 1
    error_message = "LeaveTheProtectedDistributionsAlone must deny every change verb on each named distribution, unconditionally"
  }

  # The list itself: rewriting it would drop the denies above at the next apply.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Sid == "LeaveTheProtectedListAlone" && s.Effect == "Deny" && try(s.Condition, null) == null &&
      flatten([s.Resource]) == ["arn:aws:ssm:*:123456789012:parameter/eks-agent-platform/development/ci/protected_resources"] &&
      toset(flatten([s.Action])) == toset([
        "ssm:AddTagsToResource",
        "ssm:DeleteParameter",
        "ssm:DeleteParameters",
        "ssm:LabelParameterVersion",
        "ssm:PutParameter",
      ])
    ]) == 1
    error_message = "LeaveTheProtectedListAlone must deny every write, delete, label and tag of the parameter itself, unconditionally"
  }

  # The Allow is untouched: AdministratorAccess stays the deploy role's grant
  # everywhere else.
  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if s.Effect == "Allow" && flatten([s.Action]) == ["*"] && flatten([s.Resource]) == ["*"] && try(s.Condition, null) == null
    ]) == 1
    error_message = "naming protected resources must leave the boundary's one unconditional Allow as it is"
  }
}

# An account that holds nothing else names empty lists, and the boundary gains no
# statement for them (IAM refuses a statement with no resource). That is intended,
# and the plan says so: the check warns rather than skipping in silence.
run "empty_lists_add_no_statement_and_warn_by_design" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": [], "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  assert {
    condition = [
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s.Sid
      if startswith(s.Sid, "LeaveTheProtected")
    ] == ["LeaveTheProtectedListAlone"]
    error_message = "empty lists must add no protected-resource statement, and the parameter itself must stay protected"
  }

  expect_failures = [check.protected_resources]
}

# A boundary with no parameter protects nothing beside this platform. Intended
# where the account holds nothing else, and said on the plan.
run "no_parameter_adds_no_statement_and_warns_by_design" {
  command = plan

  variables {
    create_permissions_boundary = true
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.boundary[0].json).Statement : s
      if startswith(s.Sid, "LeaveTheProtected")
    ]) == 0
    error_message = "no parameter must add no protected-resource statement"
  }

  expect_failures = [check.protected_resources]
}

run "a_secure_string_parameter_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "SecureString"
      value = <<-JSON
        {"s3_buckets": ["example-mail"], "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_parameter_missing_a_key_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": ["example-mail"], "hosted_zone_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

# A key the component does not read would be a protection the owner believes is
# in force: a misspelt key beside the right ones, or one for a kind of resource
# no statement covers.
run "a_parameter_with_another_key_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": [], "hosted_zone_ids": [], "cloudfront_distribution_ids": [], "s3_bucket": ["example-mail"]}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_parameter_holding_an_object_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": {"mail": "example-mail"}, "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_wildcard_bucket_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": ["*"], "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_bucket_arn_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": ["arn:aws:s3:::example-mail"], "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

# The deploy role reads and writes state there on every apply.
run "the_state_bucket_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": ["123456789012-us-east-1-tfstate"], "hosted_zone_ids": [], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_hosted_zone_path_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  override_data {
    target = data.aws_ssm_parameter.protected_resources
    values = {
      type  = "String"
      value = <<-JSON
        {"s3_buckets": [], "hosted_zone_ids": ["/hostedzone/Z0123456789ABCDEFGHIJ"], "cloudfront_distribution_ids": []}
      JSON
    }
  }

  expect_failures = [data.aws_ssm_parameter.protected_resources]
}

run "a_parameter_without_the_boundary_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = false
    protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
  }

  expect_failures = [var.protected_resources_parameter]
}

run "a_parameter_named_without_its_path_is_refused" {
  command = plan

  variables {
    create_permissions_boundary   = true
    protected_resources_parameter = "eks-agent-platform/development/ci/protected_resources"
  }

  expect_failures = [var.protected_resources_parameter]
}
