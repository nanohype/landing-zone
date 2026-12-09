include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/github-oidc.hcl"
  merge_strategy = "deep"
}

# Apply ONCE per account (the OIDC provider is account-global). Run locally with
# admin/SSO creds, never from deploy.yml (see THE DEPLOY ROLE'S PERMISSIONS
# below). Outputs:
#   - deploy_role_arn: the DEPLOY_ROLE_ARN secret on the `development` GitHub
#     Environment (deploy.yml/destroy.yml), and the E2E_AWS_ROLE_ARN secret on
#     `e2e` for e2e.yml.
#   - plan_role_arn: the AWS_ROLE_ARN secret on the `plan` environment (see THE
#     PLAN ROLE below). Secrets, never variables: the repository's Actions logs
#     are public, and a variable is printed unmasked.
#
# Trust is narrowed from the component default (all four workload environments,
# the union across accounts) to the environments that deploy into THIS account:
# `development` (deploy.yml/destroy.yml) and `e2e` (e2e.yml, whose job declares
# `environment: e2e`, so its token presents
# repo:nanohype/landing-zone:environment:e2e). Staging and production deploy
# into their own accounts with their own github-oidc leaf; trusting them here
# would only let a staging/production job reach the development account's role.
#
# The component validates every claim as an exact "environment:<name>": no
# wildcard (GitHub creates an unprotected environment the first time a workflow
# names one, so "environment:dev*" would admit any "devx" a branch invents), no
# pull_request or ref: claim, and never "environment:plan" or "environment:drift"
# (ci.yml's PR plan job and drift.yml declare them for the read-only plan role).
# The trust names environments, not refs: a job that
# declares `environment: development` presents the same sub from any branch, so
# the `development` and `e2e` environments need a deployment-branch policy in repo
# settings (and `e2e` required reviewers) before any policy is attached here. A
# CI job that needs this role from a non-environment context takes the same
# route: give it its own protected environment and add that claim. Adding
# "ref:refs/heads/main" is refused by the validation, because it would hand every
# workflow on main a role that can provision and destroy EKS and IAM.
#
# THE PLAN ROLE is separate and read-only. The CI plan matrix runs on
# `pull_request`, which the deploy role above must never trust — so it gets its
# own role (github-actions-plan, ReadOnlyAccess) trusted from
# repo:nanohype/landing-zone:environment:plan. That is the same environment route
# this comment prescribes, applied rather than described: ci.yml's plan job
# declares `environment: plan`, so its token presents the environment claim and
# never a branch or pull_request one. Adding required reviewers to the `plan`
# environment in repo settings gates it on a human; the trust scoping holds either
# way. plan_role_arn is what goes in the AWS_ROLE_ARN secret on `plan` — NOT
# deploy_role_arn.
#
# `plan` is the trust for THIS account only. ci.yml declares it from any branch,
# including a same-repository pull request's, which is acceptable for the
# development account and nowhere else. The component's validation reads
# `account_environments` — every environment this ACCOUNT holds, which
# live/_envcommon/aws/github-oidc.hcl computes from the tree — and accepts
# "environment:plan" only in an account holding development alone, as this one
# does. In an account holding staging or production it requires exactly
# "environment:drift" (drift.yml, whose `drift` environment admits main only)
# with github_repos exactly ["landing-zone"], whichever environment directory
# the leaf sits in: network and backup hold development directories beside their
# production ones, and the role reads the same account-wide state either way.
# So this leaf is not the pattern to copy for any other account's plan role; see
# docs/operations.md, "Required before any staging or production plan role".
#
# This leaf moved to us-east-1 before the rest of the estate followed, and the
# reason it moved first is worth keeping: the OIDC provider and both roles are
# account-GLOBAL, so pinning them to a regional tree was always a claim the
# resources do not make. That argument stands on its own and survives the SCP
# changing — which matters, because the estate-wide move that came after it was
# driven by the account OU's `guardrail-region-lock`, a different reason that
# could be repealed.

# THE DEPLOY ROLE'S PERMISSIONS. deploy.yml applies every workload-development
# leaf, and e2e.yml stands up and tears down the substrate, so the role carries
# AdministratorAccess: a scoped set would have to track every service a dozen
# components touch, and fail a deploy each time one grows. The component
# creates a boundary (create_permissions_boundary) and puts it on BOTH this role
# and the plan role. It allows everything, so AdministratorAccess and
# ReadOnlyAccess stay the grants, and denies what a CI session must never do
# directly, as itself: rewrite the boundary, the github-oidc roles (by ARN, and
# every role tagged Component = github-oidc, so the ECR Public pull leaf beside
# this one too) or the GitHub OIDC provider; strip a boundary from anything;
# assume a role or mint an IAM user, password or access key; write to
# Organizations or account settings; disable CloudTrail, GuardDuty, Config,
# Security Hub or Access Analyzer. The component refuses AdministratorAccess
# (or IAMFullAccess) without a boundary.
#
# WHAT ELSE THIS ACCOUNT HOLDS. The account reused as development also holds a
# production site and inbound mail, which AdministratorAccess would reach. The
# boundary denies every S3 action on the buckets, and every change to the
# hosted zones and CloudFront distributions, that the SSM String parameter in
# protected_resources_parameter names, and every change to SES receiving in
# any account. The names are the owner's, written once into that parameter
# (docs/operations.md, "What the CI roles may not touch"), never into this
# repository, and the plan fails until the parameter exists. An account that
# holds nothing else writes empty lists. Never name the zone a dns leaf adopts:
# dns writes its certificate validation records there.
#
# It is a guard against direct self-modification and long-lived credentials,
# NOT containment of a job that sets out to escape it. Role creation is not
# capped (a dozen components create roles, most with no boundary input), so a
# development or e2e job can create an admin role trusting this account's
# GitHub OIDC provider and step into it with AssumeRoleWithWebIdentity in the
# same job, where this boundary is never evaluated, and undo all of the above
# from there. What stops that is who can run such a job: the branch policies on
# the `development` and `e2e` environments, and `e2e`'s required reviewers. See
# the boundary section of the component's main.tf and docs/threat-model.md,
# section 1.
#
# Consequences for CI: a deploy.yml run with component=all reaches this leaf and
# the ECR Public pull leaf too. The only write it can make there is the
# per-commit Revision default tag, which the boundary leaves writable; any other
# change is refused with AccessDenied and goes in with a local apply under the
# account's own admin credentials (docs/operations.md). A destroy.yml run with
# component=all fails at both leaves by design, after destroying the rest:
# they are removed only by a local destroy.
#
# The account already has the GitHub Actions OIDC provider (AWS allows one per
# issuer), so this component references it rather than creating a second.
inputs = {
  github_repos                = ["landing-zone"]
  allowed_subject_claims      = ["environment:development", "environment:e2e"]
  create_oidc_provider        = false
  managed_policy_arns         = ["arn:aws:iam::aws:policy/AdministratorAccess"]
  create_permissions_boundary = true

  protected_resources_parameter = "/eks-agent-platform/development/ci/protected_resources"
}
