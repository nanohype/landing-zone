locals {
  # Subject claims the deploy role trusts: the cartesian product of the configured
  # repos and the allowed claim suffixes (repo:<org>/<repo>:<claim>). The default
  # claim set is the four GitHub Environments the deploy/destroy/e2e workflows
  # declare, each an exact name (validated: no wildcard, no pull_request or ref:
  # claim, never environment:plan or environment:drift, which the PR plan job and
  # drift.yml declare and the read-only plan role trusts). Only Actions workflows
  # in these repos that declare
  # one of these environments may assume the role — from any ref, so each
  # environment's own deployment-branch policy is part of this control.
  subjects = flatten([
    for r in var.github_repos : [
      for c in var.allowed_subject_claims : "repo:${var.github_org}/${r}:${c}"
    ]
  ])

  tags = merge(var.tags, {
    Component = "github-oidc"
    Team      = var.team
  })
}

################################################################################
# GitHub Actions OIDC provider
#
# One provider per account for this issuer. If the account already has it
# (created out of band or by another stack), set create_oidc_provider = false
# to reference the existing one instead of conflicting on a second create.
################################################################################

resource "aws_iam_openid_connect_provider" "github" {
  count           = var.create_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = var.oidc_thumbprints
  tags            = local.tags
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

################################################################################
# Permissions boundary — the ceiling on every role this component creates
#
# Created when create_permissions_boundary is set, and then attached to the
# deploy role, the plan role and the ECR Public pull role (as
# permissions_boundary_arn is when supplied instead; an ECR Public pull leaf
# supplies the github-oidc leaf's boundary that way). It grants nothing: the first statement allows everything, so the
# managed policies attached to each role (AdministratorAccess on a deploy role,
# ReadOnlyAccess on the plan role) stay the effective grant. What it adds is a
# set of denies that hold whatever is attached to the role, because an identity
# policy cannot widen past a boundary and an explicit deny beats any allow.
#
# WHAT IT IS FOR. A guard on what a CI session does DIRECTLY, as itself: the
# one-call mistakes and shortcuts that turn an administering job into a change
# of the account's CI trust or audit, or into a change to what else the account
# holds. Five answers, one to four statements each:
#
#   1. Rewrite its own definition. The boundary policy, the roles a github-oidc
#      leaf creates (this leaf's deploy and plan roles by ARN, and any role tagged
#      Component = github-oidc, which covers the ECR Public pull role on its own
#      leaf in the same account) and the GitHub OIDC provider are changed by a
#      local apply with the account's own admin credentials, never by the
#      identities they define. Without this, one AttachRolePolicy or
#      UpdateAssumeRolePolicy turns a development deploy job into a wider trust,
#      and one CreatePolicyVersion turns this boundary into an allow-all. Tags
#      are protected only where something reads them: the Component tag on a
#      role, which the tag-keyed statement selects on. Every other tag on these
#      resources is left writable, because the root config stamps a per-commit
#      Revision default tag on everything, and refusing that retag would fail
#      every deploy.yml component=all run at this leaf.
#   2. Shed a ceiling. Delete{Role,User}PermissionsBoundary is refused on every
#      principal: stripping a boundary is the single call that uncaps a
#      principal, and no deploy removes one (a component that drops a boundary
#      input is a local apply; docs/troubleshooting.md).
#   3. Step directly into a principal this boundary does not cap, or leave a
#      credential behind. sts:AssumeRole is refused (nothing the deploy,
#      destroy, e2e or plan jobs run chains into a role; the providers mint EKS
#      tokens from the job's own identity), and so is minting an IAM user, a
#      console password or a long-lived key, which would outlive the job's
#      one-hour session.
#   4. Act beyond the account, or blind its audit. Writes to Organizations and
#      to account settings (leave the org, close the account, change its
#      contacts or regions) are not CI business in a member account; the reads
#      stay open, because an Identity Center-backed Grafana workspace
#      (managed-monitoring) calls organizations:DescribeOrganization as the
#      caller. The audit-service verbs are exactly org-scp's
#      DenyDisablingSecurity, which this repo authors but ships unattached
#      (docs/threat-model.md, section 6): this boundary holds them for the most
#      exposed admin principal in the account whether or not that SCP is in
#      force. No component in a workload account manages a trail, a detector, a
#      recorder, Security Hub or an analyzer, so no deploy needs them.
#   5. Reach what else the account holds. An account can hold its owner's site
#      and inbound mail beside this platform (the one reused as development
#      does), and AdministratorAccess reaches both. Every S3 action, and every
#      change, is refused on the buckets, hosted zones and CloudFront
#      distributions protected_resources_parameter names; the names are in an
#      SSM parameter the owner writes, never in this repository, and the
#      parameter itself is refused too. In every account, SES receiving (receipt
#      rules, rule sets, receipt filters), S3 access points and the domain's
#      registration are refused, because no component here manages any of them.
#
# WHAT IT IS NOT: containment of a job that sets out to escape it. Role creation
# is not capped (below), so a job holding this role can create a role with
# AdministratorAccess that trusts the account's existing GitHub OIDC provider,
# request a fresh token in the same job (it has id-token: write) and call
# sts:AssumeRoleWithWebIdentity, which is unauthenticated, so this boundary is
# never evaluated on it. UpdateAssumeRolePolicy on an existing unprotected role
# works the same way, and so does a role trusting a principal outside the
# account, or an uncapped role handed to compute the job starts. From any of
# them every protection above can be undone. IAM has no condition key on a
# trust policy's contents, so no deny here can refuse "a role trusting GitHub";
# denying CreateOpenIDConnectProvider/CreateSAMLProvider would close two doors
# of many and is left out for that reason. What stops a deliberate job is who
# can run one: the branch policies on the development and e2e environments and
# e2e's required reviewers.
#
# WHY ROLE CREATION IS NOT CAPPED. Capping it means a Deny on CreateRole and
# PutRolePermissionsBoundary unless iam:PermissionsBoundary is an allowed
# boundary, as fleet-vend's vend boundary does. The development tree creates
# roles in a dozen components (cluster and its EKS/Karpenter modules,
# cluster-addons, druid, pipeline, governance, managed-monitoring, backup,
# model-import, network's flow logs, agent-iam), most with no boundary input,
# and two more (break-glass, fleet-hub) put a boundary of their own on theirs,
# so that Deny would fail the first deploy.yml run on every role it touches. It
# would also be the wrong ceiling for them: these denies are written for a CI
# session, and the agent-platform operator, for one, assumes roles at runtime.
# Closing it means threading a boundary input through every role-creating
# component and allowlisting the boundaries they carry; docs/threat-model.md,
# section 1, states the residual until then.
################################################################################

# Read when the boundary builds ARNs in this account, or when the plan role's
# object-read deny names this account's state bucket.
data "aws_caller_identity" "current" {
  count = var.create_permissions_boundary || var.create_plan_role ? 1 : 0
}

data "aws_partition" "current" {
  count = var.create_permissions_boundary || var.create_plan_role ? 1 : 0
}

locals {
  boundary_partition = var.create_permissions_boundary ? data.aws_partition.current[0].partition : ""
  boundary_account   = var.create_permissions_boundary ? data.aws_caller_identity.current[0].account_id : ""

  # Built rather than read from aws_iam_policy.boundary, because the policy names
  # its own ARN (ProtectThisBoundary) and a resource cannot reference itself. The
  # roles use the same string, so a plan shows the exact boundary they will carry;
  # depends_on on each role orders the policy's creation first.
  created_boundary_arn = var.create_permissions_boundary ? "arn:${local.boundary_partition}:iam::${local.boundary_account}:policy/${var.permissions_boundary_name}" : null

  # What every role this component creates carries: the boundary this component
  # creates, the one supplied in permissions_boundary_arn (the two are mutually
  # exclusive), or none.
  permissions_boundary_arn = var.create_permissions_boundary ? local.created_boundary_arn : (var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null)

  # The roles this leaf creates, by ARN. The tag-keyed statement below also
  # covers them; naming them as well keeps them protected on a role that predates
  # the Component tag.
  protected_role_arns = var.create_permissions_boundary ? concat(
    var.create_deploy_role ? ["arn:${local.boundary_partition}:iam::${local.boundary_account}:role/${var.role_name}"] : [],
    var.create_plan_role ? ["arn:${local.boundary_partition}:iam::${local.boundary_account}:role/${var.plan_role_name}"] : [],
  ) : []

  # Every write that changes what a role is: its trust, its policies, its
  # boundary, or its existence. Tags are ProtectTheComponentTag's, keyed on the
  # one tag anything reads.
  role_definition_actions = [
    "iam:DeleteRole",
    "iam:UpdateRole",
    "iam:UpdateRoleDescription",
    "iam:UpdateAssumeRolePolicy",
    "iam:AttachRolePolicy",
    "iam:DetachRolePolicy",
    "iam:PutRolePolicy",
    "iam:DeleteRolePolicy",
    "iam:PutRolePermissionsBoundary",
    "iam:DeleteRolePermissionsBoundary",
  ]
}

# What else the account holds, as its owner names it: protected_resources_parameter
# is an SSM String parameter holding
#   {"s3_buckets": [...], "hosted_zone_ids": [...], "cloudfront_distribution_ids": [...]}
# so no name is written in this public repository. The data source marks the value
# sensitive, and it stays so: no plan shows the names, the drift issues included.
data "aws_ssm_parameter" "protected_resources" {
  count = var.create_permissions_boundary && var.protected_resources_parameter != "" ? 1 : 0
  name  = var.protected_resources_parameter

  lifecycle {
    postcondition {
      condition     = self.type == "String"
      error_message = "${var.protected_resources_parameter} must be a String parameter: the read-only plan and drift roles cannot decrypt a SecureString."
    }
    postcondition {
      condition = try(
        toset(keys(jsondecode(self.value))) == toset(["s3_buckets", "hosted_zone_ids", "cloudfront_distribution_ids"]) &&
        alltrue([for v in values(jsondecode(self.value)) : can(tolist(v))]),
        false
      )
      error_message = "${var.protected_resources_parameter} must hold a JSON object with exactly the keys s3_buckets, hosted_zone_ids and cloudfront_distribution_ids, each a list, empty where the account holds none."
    }
    postcondition {
      # Names alone: no ARN, and no wildcard, which would deny far more than the
      # owner's resources. Nor this account's state bucket, which the deploy role
      # reads and writes on every apply.
      condition = try(alltrue(concat(
        [for b in jsondecode(self.value).s3_buckets : can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", b)) && !endswith(b, "-tfstate")],
        [for z in jsondecode(self.value).hosted_zone_ids : can(regex("^Z[A-Z0-9]{1,32}$", z))],
        [for d in jsondecode(self.value).cloudfront_distribution_ids : can(regex("^E[A-Z0-9]{1,32}$", d))],
      )), false)
      error_message = "${var.protected_resources_parameter} must name each bucket by its name, each hosted zone by its id (Z...) and each distribution by its id (E...), with no ARN or wildcard, and no state bucket (<account>-<region>-tfstate)."
    }
  }
}

locals {
  # Always sensitive, so the statements below are switched on the same way whether
  # or not a parameter is named, and nothing from it reaches a plan's output.
  protected_resources = jsondecode(
    var.create_permissions_boundary && var.protected_resources_parameter != ""
    ? data.aws_ssm_parameter.protected_resources[0].value
    : sensitive(jsonencode({ s3_buckets = [], hosted_zone_ids = [], cloudfront_distribution_ids = [] }))
  )

  protected_bucket_arns = flatten([
    for b in local.protected_resources.s3_buckets :
    ["arn:${local.boundary_partition}:s3:::${b}", "arn:${local.boundary_partition}:s3:::${b}/*"]
  ])
  protected_zone_arns = [
    for z in local.protected_resources.hosted_zone_ids : "arn:${local.boundary_partition}:route53:::hostedzone/${z}"
  ]
  protected_distribution_arns = [
    for d in local.protected_resources.cloudfront_distribution_ids :
    "arn:${local.boundary_partition}:cloudfront::${local.boundary_account}:distribution/${d}"
  ]
}

data "aws_iam_policy_document" "boundary" {
  count = var.create_permissions_boundary ? 1 : 0

  statement {
    sid       = "AllowWhatTheIdentityPolicyGrants"
    effect    = "Allow"
    actions   = ["*"]
    resources = ["*"]
  }

  # 1. Its own definition: this policy, ...
  statement {
    sid    = "ProtectThisBoundary"
    effect = "Deny"
    actions = [
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
      "iam:SetDefaultPolicyVersion",
      "iam:DeletePolicy",
    ]
    resources = [local.created_boundary_arn]
  }

  # ... the roles this leaf creates, ...
  statement {
    sid       = "ProtectTheseCiRoles"
    effect    = "Deny"
    actions   = local.role_definition_actions
    resources = local.protected_role_arns
  }

  # ... every role any github-oidc leaf creates (the ECR Public pull role trusts
  # pull_request, so a deploy session attaching a policy to it would hand that
  # policy to every same-repository pull request), ...
  statement {
    sid       = "ProtectEveryGithubOidcRole"
    effect    = "Deny"
    actions   = local.role_definition_actions
    resources = ["arn:${local.boundary_partition}:iam::${local.boundary_account}:role/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Component"
      values   = ["github-oidc"]
    }
  }

  # ... and the Component tag that statement selects on: retagging it off a
  # role would take that role out of the statement above. Only that key is
  # refused, so the per-commit Revision default tag a deploy.yml run rewrites
  # still goes through. aws:ResourceTag is absent while a role is being
  # created, so a component creating its own role with a Component tag (which
  # IAM authorizes as iam:TagRole) is not caught here.
  statement {
    sid    = "ProtectTheComponentTag"
    effect = "Deny"
    actions = [
      "iam:TagRole",
      "iam:UntagRole",
    ]
    resources = ["arn:${local.boundary_partition}:iam::${local.boundary_account}:role/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Component"
      values   = ["github-oidc"]
    }

    condition {
      test     = "ForAnyValue:StringEquals"
      variable = "aws:TagKeys"
      values   = ["Component"]
    }
  }

  # ... and the identity provider every one of those trusts names.
  statement {
    sid    = "ProtectTheGithubOidcProvider"
    effect = "Deny"
    actions = [
      "iam:DeleteOpenIDConnectProvider",
      "iam:UpdateOpenIDConnectProviderThumbprint",
      "iam:AddClientIDToOpenIDConnectProvider",
      "iam:RemoveClientIDFromOpenIDConnectProvider",
    ]
    resources = [local.oidc_provider_arn]
  }

  # 2. Shedding a ceiling, from any principal.
  statement {
    sid    = "DenyStrippingABoundary"
    effect = "Deny"
    actions = [
      "iam:DeleteRolePermissionsBoundary",
      "iam:DeleteUserPermissionsBoundary",
    ]
    resources = ["*"]
  }

  # 3. Stepping directly into a principal this boundary does not cap, or leaving
  #    a credential behind.
  statement {
    sid    = "DenyLeavingThisBoundary"
    effect = "Deny"
    actions = [
      "sts:AssumeRole",
      "iam:CreateUser",
      "iam:CreateLoginProfile",
      "iam:UpdateLoginProfile",
      "iam:CreateAccessKey",
      "iam:CreateServiceSpecificCredential",
    ]
    resources = ["*"]
  }

  # 4. Beyond the account, and its audit. Every Organizations and Account verb
  #    that is not a read (Describe*, List*, Get*), by verb prefix, so an action
  #    AWS adds under one of these verbs is covered when it ships.
  statement {
    sid    = "DenyOrganizationAndAccountWrites"
    effect = "Deny"
    actions = [
      "organizations:Accept*",
      "organizations:Attach*",
      "organizations:Cancel*",
      "organizations:Close*",
      "organizations:Create*",
      "organizations:Decline*",
      "organizations:Delete*",
      "organizations:Deregister*",
      "organizations:Detach*",
      "organizations:Disable*",
      "organizations:Enable*",
      "organizations:Invite*",
      "organizations:Leave*",
      "organizations:Move*",
      "organizations:Put*",
      "organizations:Register*",
      "organizations:Remove*",
      "organizations:Tag*",
      "organizations:Untag*",
      "organizations:Update*",
      "account:Accept*",
      "account:Close*",
      "account:Delete*",
      "account:Disable*",
      "account:Enable*",
      "account:Put*",
      "account:Start*",
    ]
    resources = ["*"]
  }

  statement {
    # The verbs of org-scp's DenyDisablingSecurity, held here for this one
    # principal whether or not that SCP is attached.
    sid    = "DenyDisablingSecurityServices"
    effect = "Deny"
    actions = [
      "cloudtrail:DeleteTrail",
      "cloudtrail:StopLogging",
      "cloudtrail:UpdateTrail",
      "guardduty:DeleteDetector",
      "guardduty:DisassociateFromMasterAccount",
      "guardduty:UpdateDetector",
      "config:DeleteConfigurationRecorder",
      "config:DeleteDeliveryChannel",
      "config:StopConfigurationRecorder",
      "securityhub:DisableSecurityHub",
      "securityhub:DeleteMembers",
      "securityhub:DisassociateFromMasterAccount",
      "access-analyzer:DeleteAnalyzer",
    ]
    resources = ["*"]
  }

  # 5. What else the account holds. Every role this leaf creates is denied, on
  #    what protected_resources_parameter names:
  #      - every S3 action on each bucket and on its objects;
  #      - every change to each hosted zone: its records, its VPC associations,
  #        its DNSSEC and key-signing keys, its tags, its existence;
  #      - every change to each CloudFront distribution, an invalidation and its
  #        tags included.
  #    No component here manages any of them: dns creates the zones it writes to
  #    (in adopt mode it writes to the zone it adopts, which must not be named
  #    here), and nothing here uses CloudFront. A statement is left out while its
  #    list is empty, since IAM refuses a statement with no resource.
  dynamic "statement" {
    for_each = nonsensitive(length(local.protected_bucket_arns) > 0) ? [1] : []
    content {
      sid       = "LeaveTheProtectedBucketsAlone"
      effect    = "Deny"
      actions   = ["s3:*"]
      resources = local.protected_bucket_arns
    }
  }

  dynamic "statement" {
    for_each = nonsensitive(length(local.protected_zone_arns) > 0) ? [1] : []
    content {
      sid    = "LeaveTheProtectedHostedZonesAlone"
      effect = "Deny"
      actions = [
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
      ]
      resources = local.protected_zone_arns
    }
  }

  dynamic "statement" {
    for_each = nonsensitive(length(local.protected_distribution_arns) > 0) ? [1] : []
    content {
      sid    = "LeaveTheProtectedDistributionsAlone"
      effect = "Deny"
      actions = [
        "cloudfront:Associate*",
        "cloudfront:Copy*",
        "cloudfront:Create*",
        "cloudfront:Delete*",
        "cloudfront:Disassociate*",
        "cloudfront:Tag*",
        "cloudfront:Untag*",
        "cloudfront:Update*",
      ]
      resources = local.protected_distribution_arns
    }
  }

  # The list itself. Whoever can rewrite protected_resources_parameter can empty
  # it, and the next apply drops the denies above behind a (sensitive value)
  # diff, so no role this leaf creates writes, deletes, relabels or retags it.
  # The path names it; its region is left open.
  dynamic "statement" {
    for_each = var.protected_resources_parameter != "" ? [1] : []
    content {
      sid    = "LeaveTheProtectedListAlone"
      effect = "Deny"
      actions = [
        "ssm:AddTagsToResource",
        "ssm:DeleteParameter",
        "ssm:DeleteParameters",
        "ssm:LabelParameterVersion",
        "ssm:PutParameter",
      ]
      resources = ["arn:${local.boundary_partition}:ssm:*:${local.boundary_account}:parameter${var.protected_resources_parameter}"]
    }
  }

  # Inbound mail, in any account: nothing here manages SES receiving, so no role
  # this leaf creates changes a receipt rule, a rule set or a receipt filter.
  statement {
    sid    = "LeaveInboundMailAlone"
    effect = "Deny"
    actions = [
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
    ]
    resources = ["*"]
  }

  # An S3 access point is a second way into a bucket: a request through one is
  # authorized against the access point's ARN, which the bucket denies above do
  # not name. A multi-Region access point is the same route across regions. No
  # component here uses either, so in any account no role this leaf creates
  # makes one or sets its policy.
  statement {
    sid    = "NoS3AccessPoints"
    effect = "Deny"
    actions = [
      "s3:CreateAccessPoint*",
      "s3:CreateMultiRegionAccessPoint",
      "s3:PutAccessPointPolicy*",
      "s3:PutMultiRegionAccessPointPolicy",
    ]
    resources = ["*"]
  }

  # The domain's registration, in any account. A nameserver change at the
  # registrar repoints the whole domain, its site and mail included, as surely
  # as a change to its zone; a transfer, an auth code, a lifted transfer lock
  # or a push moves it out of the account; and a delete gives it up. These
  # actions take no resource ARN, and no component here registers a domain.
  statement {
    sid    = "LeaveTheDomainRegistrationAlone"
    effect = "Deny"
    actions = [
      "route53domains:DeleteDomain",
      "route53domains:DisableDomainTransferLock",
      "route53domains:PushDomain",
      "route53domains:RetrieveDomainAuthCode",
      "route53domains:TransferDomain*",
      "route53domains:UpdateDomainContact*",
      "route53domains:UpdateDomainNameservers",
    ]
    resources = ["*"]
  }
}

# Said on every plan rather than skipped in silence: a boundary that protects
# nothing beside this platform is right only where the account holds nothing
# else. A failed check warns; it does not stop the plan.
check "protected_resources" {
  assert {
    condition     = !var.create_permissions_boundary || var.protected_resources_parameter != ""
    error_message = "No protected_resources_parameter is named, so the boundary denies the CI roles nothing the account holds beside this platform. That is intended only where the account holds nothing else (docs/operations.md, What the CI roles may not touch)."
  }

  assert {
    condition     = var.protected_resources_parameter == "" || nonsensitive(length(local.protected_bucket_arns) + length(local.protected_zone_arns) + length(local.protected_distribution_arns) > 0)
    error_message = "${var.protected_resources_parameter} names no bucket, hosted zone or distribution, so the boundary protects nothing the account holds beside this platform. That is intended only where the account holds nothing else."
  }
}

# name and description are both ForceNew on aws_iam_policy, and AWS refuses to
# delete a policy while a role uses it as a boundary (DeleteConflict), so a
# change to either plans a destroy-then-create that fails part way. Keep the
# description as it is; renaming the boundary means taking it off both roles
# first (docs/operations.md).
resource "aws_iam_policy" "boundary" {
  count       = var.create_permissions_boundary ? 1 : 0
  name        = var.permissions_boundary_name
  description = "Permissions boundary on the GitHub Actions deploy and plan roles (github-oidc component)"
  policy      = data.aws_iam_policy_document.boundary[0].json
  tags        = local.tags
}

################################################################################
# Deploy role — assumed by GitHub Actions to provision/destroy the substrate
#
# Trust is scoped to workflows in the configured repos ONLY (the load-bearing
# control). The role ships with NO permissions — attach the managed policies CI
# needs via managed_policy_arns. Inert until you do, which is the safe default
# for a role that isn't used by default. AdministratorAccess is refused without a
# boundary (create_permissions_boundary, or permissions_boundary_arn): the
# workload-development leaf attaches it under the boundary above.
#
# NOTE: the org currently runs `deploy` and the e2e as LOCAL execs with SSO
# credentials — neither assumes this role. It exists for the OPTIONAL GitHub
# Actions CI path; its ARN goes in the DEPLOY_ROLE_ARN secret on the GitHub
# Environment deploy.yml/destroy.yml declare, and in the E2E_AWS_ROLE_ARN secret
# on `e2e` for e2e.yml — never in AWS_ROLE_ARN, the secret on the `plan`
# environment that holds plan_role_arn for ci.yml's plan job, or in
# DRIFT_PLAN_ROLE_ARNS, the secret on the `drift` GitHub Environment that maps
# each account directory to that account's plan_role_arn for drift.yml.
################################################################################

data "aws_iam_policy_document" "trust" {
  count = var.create_deploy_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.subjects
    }
  }
}

resource "aws_iam_role" "deploy" {
  count                = var.create_deploy_role ? 1 : 0
  name                 = var.role_name
  assume_role_policy   = data.aws_iam_policy_document.trust[0].json
  permissions_boundary = local.permissions_boundary_arn
  max_session_duration = var.max_session_duration
  description          = "GitHub Actions deploy/e2e role, trust scoped to ${join(", ", local.subjects)}"
  tags                 = local.tags

  # The boundary ARN is built (see local.created_boundary_arn), so the policy
  # must exist before a role names it.
  depends_on = [aws_iam_policy.boundary]
}

resource "aws_iam_role_policy_attachment" "deploy" {
  for_each   = var.create_deploy_role ? toset(var.managed_policy_arns) : toset([])
  role       = aws_iam_role.deploy[0].name
  policy_arn = each.value
}

################################################################################
# Plan role — assumed by the CI plan matrix on pull requests
#
# SEPARATE from the deploy role on purpose. The plan matrix runs on
# `pull_request`, and the deploy role deliberately does not trust that context:
# it can provision and destroy EKS and IAM, and a fork's PR or an untrusted
# branch must never assume it. Widening the deploy role's trust to reach the
# plan matrix would hand every PR the role that can tear down the substrate.
#
# So the plan matrix gets its own role, trusted from a GitHub ENVIRONMENT rather
# than from the pull_request context directly. An environment is the escape
# hatch the deploy leaf already prescribes for jobs that need a role from a
# non-environment context, and it is human-gateable: required reviewers on the
# `plan` environment mean a PR from an untrusted branch waits for approval
# before any AWS credential is issued. The sub becomes
# repo:<org>/<repo>:environment:plan, never a bare branch or pull_request claim.
#
# That holds for the development account only. ci.yml's PR plan job declares
# `plan` from any branch, so in an account holding staging or production the
# plan role trusts exactly environment:drift, from landing-zone alone, instead:
# drift.yml declares it, and landing-zone's drift environment admits main only,
# so no pull request reaches a staging or production account's state. The
# validations tie the claim to var.account_environments — every environment the
# ACCOUNT holds, computed from the tree by envcommon — rather than to the leaf's
# own environment, because the role is account-global and the account's one
# state bucket holds every environment's state: a leaf in the development
# directory of the network or backup account cannot ship the development trust
# either. An account holding neither (management, fleet, shared-services) gets
# no plan role.
#
# READ SCOPE, stated rather than discovered: ReadOnlyAccess is account-wide read,
# and that includes the Terraform state bucket. State holds plaintext values for
# every resource whose provider does not mark an attribute sensitive. A principal
# that can run `terragrunt plan` can already read state by construction — plan
# reads state — so this is a property of letting CI plan at all, not a defect in
# this role. It is written down here so the next reader does not discover it.
# What it no longer reads is any other S3 object (plan_object_reads, below).
################################################################################

locals {
  plan_subjects = flatten([
    for r in var.github_repos : [
      for c in var.plan_allowed_subject_claims : "repo:${var.github_org}/${r}:${c}"
    ]
  ])
}

data "aws_iam_policy_document" "plan_trust" {
  count = var.create_plan_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.plan_subjects
    }
  }
}

resource "aws_iam_role" "plan" {
  count                = var.create_plan_role ? 1 : 0
  name                 = var.plan_role_name
  assume_role_policy   = data.aws_iam_policy_document.plan_trust[0].json
  permissions_boundary = local.permissions_boundary_arn
  max_session_duration = var.max_session_duration
  description          = "GitHub Actions plan role (read-only), trust scoped to ${join(", ", local.plan_subjects)}"
  tags                 = local.tags

  depends_on = [aws_iam_policy.boundary]
}

resource "aws_iam_role_policy_attachment" "plan" {
  for_each   = var.create_plan_role ? toset(var.plan_managed_policy_arns) : toset([])
  role       = aws_iam_role.plan[0].name
  policy_arn = each.value
}

# The plan role reads no S3 object but state.
#
# ReadOnlyAccess grants s3:GetObject* on every bucket the account holds, and an
# account can hold buckets that have nothing to do with this platform: its
# owner's mail, a site, anything else kept there. A plan reads no object but
# state: nothing under components/, modules/ or fleet/ manages or reads an S3
# object, and the plan jobs in ci.yml and drift.yml run with -lock=false, so they
# write no lock object either. So this denies every object read but those in
# this account's state buckets, whatever bucket holds the object and whatever
# that bucket's policy allows. root.hcl names each one <account>-<region>-tfstate,
# one per region an account's leaves deploy from, so the exception names every
# region: the role is account-global, and a leaf in a second region keeps its
# state in that region's bucket. Nothing here names any other bucket after the
# account (scripts/init-backend-aws.sh names the state bucket, and
# protected_resources_parameter refuses a -tfstate name as a protected bucket).
# IAM's * also matches a /, so the exception would also reach an object whose
# key holds -tfstate/ in some other bucket named <account>-...; no such bucket
# exists here. The account is read at apply, so no name is written here. A
# component that comes to manage or read an object outside a state bucket
# fails its plan on this deny, and has to widen it.
data "aws_iam_policy_document" "plan_object_reads" {
  count = var.create_plan_role ? 1 : 0

  statement {
    sid           = "ReadNoObjectButState"
    effect        = "Deny"
    actions       = ["s3:GetObject*"]
    not_resources = ["arn:${data.aws_partition.current[0].partition}:s3:::${data.aws_caller_identity.current[0].account_id}-*-tfstate/*"]
  }
}

resource "aws_iam_role_policy" "plan_object_reads" {
  count  = var.create_plan_role ? 1 : 0
  name   = "read-no-object-but-state"
  role   = aws_iam_role.plan[0].name
  policy = data.aws_iam_policy_document.plan_object_reads[0].json
}

################################################################################
# ECR Public pull role — assumed by CI jobs that pull from public.ecr.aws
#
# ECR Public meters an anonymous client by its source address, and a hosted
# runner shares its address with every other workflow scheduled onto it, so an
# anonymous pull can arrive with that address's data allowance already spent and
# fail with TOOMANYREQUESTS no retry outlasts. An authenticated pull is metered
# against the AWS account that issued the token instead.
#
# The role trusts pull_request, which the deploy and plan roles refuse. That
# holds because of what the role can do: its only permissions mint an ECR Public
# authorization token, and that token reads public repositories — data any
# anonymous client can already read. A pull request that obtains it gains a
# quota, never access. The role carries no managed policy, so nothing this
# component attaches later can widen it. It carries the component's permissions
# boundary, as the deploy and plan roles do: a boundary only narrows a role, and
# this one keeps a policy attached to it outside this component under the same
# denies.
#
# GitHub issues no OIDC token to a workflow running for a pull request from a
# fork, so fork pull requests never reach this trust; those jobs pull
# anonymously.
################################################################################

locals {
  ecr_public_pull_subjects = flatten([
    for r in var.ecr_public_pull_repos : [
      for c in var.ecr_public_pull_subject_claims : "repo:${var.github_org}/${r}:${c}"
    ]
  ])
}

data "aws_iam_policy_document" "ecr_public_pull_trust" {
  count = var.create_ecr_public_pull_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.ecr_public_pull_subjects
    }
  }
}

# An authenticated pull from public.ecr.aws needs exactly these two actions, and
# both are account-level calls with no resource to scope to, so the resource is
# "*":
# https://docs.aws.amazon.com/AmazonECR/latest/public/docker-pull-ecr-image.html
# ECR Public issues tokens from us-east-1 only, so the caller requests the token
# there whatever region the rest of its job uses:
# https://docs.aws.amazon.com/AmazonECR/latest/public/public-registry-auth.html
data "aws_iam_policy_document" "ecr_public_pull" {
  count = var.create_ecr_public_pull_role ? 1 : 0

  statement {
    sid    = "EcrPublicPullToken"
    effect = "Allow"
    actions = [
      "ecr-public:GetAuthorizationToken",
      "sts:GetServiceBearerToken",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "ecr_public_pull" {
  count                = var.create_ecr_public_pull_role ? 1 : 0
  name                 = var.ecr_public_pull_role_name
  assume_role_policy   = data.aws_iam_policy_document.ecr_public_pull_trust[0].json
  max_session_duration = var.max_session_duration
  permissions_boundary = local.permissions_boundary_arn
  description          = "GitHub Actions ECR Public pull role, trust scoped to ${join(", ", local.ecr_public_pull_subjects)}"
  tags                 = local.tags
}

resource "aws_iam_role_policy" "ecr_public_pull" {
  count  = var.create_ecr_public_pull_role ? 1 : 0
  name   = "ecr-public-pull"
  role   = aws_iam_role.ecr_public_pull[0].id
  policy = data.aws_iam_policy_document.ecr_public_pull[0].json
}
