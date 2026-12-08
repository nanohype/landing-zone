################################################################################
# agent-iam — the AWS IAM substrate for the eks-agent-platform operator.
#
# Provisions: the operator's own IRSA role (scoped to mint per-tenant roles
# under a fixed path, gated by a permissions boundary), the tenant permissions
# boundary (the ceiling for every tenant role), the tenant baseline managed
# policy, and the SSM parameters the operator reads at startup
# (/eks-agent-platform/<cluster-name>/agent-iam/*).
################################################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id       = data.aws_caller_identity.current.account_id
  partition        = data.aws_partition.current.partition
  role_name_prefix = "${var.cluster_name}-agent-platform"

  # Path every tenant role is minted under. The operator's IAM permissions are
  # scoped to this path so it can never touch roles outside it. Matches the
  # operator default (controller.tenantRoleName / TenantIAMPath).
  tenant_role_path = "/eks-agent-platform/tenants/"
  tenant_role_arn  = "arn:${local.partition}:iam::${local.account_id}:role${local.tenant_role_path}*"

  # The operator's idempotency GetRole runs before the role exists, so IAM
  # authorizes against the bare-name ARN (root path) rather than the path ARN.
  # Allow the tenant-role name pattern (<cluster_name>-*-tenant) so that pre-create
  # GetRole resolves to NoSuchEntity instead of AccessDenied.
  tenant_role_name_arn = "arn:${local.partition}:iam::${local.account_id}:role/${var.cluster_name}-*-tenant"

  # Per-Platform session role, created by the operator's Platform controller from
  # spec.attribution (operators + sessionRoleMaxDurationSeconds). Named
  # <cluster_name>-<platform>-session at the ROOT path — not under the tenant path — so the
  # tenant statements above do not cover it and the operator could not manage the
  # role its own controller creates. Same name-scoped shape as tenant_role_name_arn.
  platform_session_role_arn = "arn:${local.partition}:iam::${local.account_id}:role/${var.cluster_name}-*-session"

  ssm_prefix = "/eks-agent-platform/${var.cluster_name}/agent-iam"

  # Expand the model allowlist into the resource ARNs a Bedrock invoke grant
  # needs: the account's cross-region inference profiles that route to each model,
  # and the model's foundation-model ARN (AWS-owned, so an empty account segment;
  # any region). Invoking through an inference profile authorizes against BOTH the
  # profile and the underlying model, so a usable allowlist must grant both forms.
  # A tenant reaches a model only through one of these profiles: the model grant
  # is conditioned on bedrock:InferenceProfileArn, which Bedrock sets on the
  # foundation-model check of a call made through a profile and leaves absent on a
  # direct call.
  #
  # The profile ARN is prefixed with an explicit geo set rather than a bare `*`.
  # `inference-profile/*anthropic.*` reads as "the geo prefix, whatever it is",
  # but IAM does not read intent — it matches any profile name CONTAINING the
  # family, so a profile called `staging-anthropic.rerouted` satisfies it. Profiles
  # are account-scoped and a tenant role cannot create one, so this is a second
  # line rather than the first; it is cheap, and the first line is one grant away
  # from being someone else's mistake.
  #
  # The default is us. alone because llm-policy names us-east-1 as the only
  # preferred region and requires the geo prefix to match the deploy region. A
  # fork deploying elsewhere widens this deliberately, which is the point of it
  # being a variable rather than a literal.
  # An empty allowlist grants nothing: the Bedrock invoke statements are dropped
  # from the baseline entirely (see the conditional in the policy below) rather than
  # emitted with Resource=["*"]. Empty meaning "everything" is the wrong direction
  # for a grant — the reading a caller expects from [] is none, and it is the value
  # an allowlist rendered from a set of Platform CRs takes whenever that set is
  # empty. Any-model is still reachable by writing ["*"] in the list, where an
  # auditor reading the config can see it.
  bedrock_baseline_profile_arns = flatten([
    for id in var.bedrock_allowed_model_ids : [
      for geo in var.bedrock_inference_profile_geos :
      "arn:${local.partition}:bedrock:*:${local.account_id}:inference-profile/${geo}${id}"
    ]
  ])
  bedrock_baseline_model_arns = [
    for id in var.bedrock_allowed_model_ids : "arn:${local.partition}:bedrock:*::foundation-model/${id}"
  ]

  # Every numbered version of the platform guardrail. A model call names one as
  # guardrailIdentifier plus guardrailVersion, which Bedrock evaluates as
  # bedrock:GuardrailIdentifier = <arn>:<version>. ":*" admits each numbered
  # version, so publishing a new one needs no change here, and refuses DRAFT, whose
  # identifier carries no version: a numbered version never changes, DRAFT does.
  bedrock_guardrail_versions = "${var.bedrock_guardrail_arn}:*"

  # The key the invoke grants add when the guardrail is enforced, and nothing
  # when it is not: a grant whose condition names no guardrail is unchanged.
  bedrock_guardrail_condition = var.enforce_bedrock_guardrail ? {
    "bedrock:GuardrailIdentifier" = local.bedrock_guardrail_versions
  } : {}

  tags = merge(var.tags, {
    Component = "agent-iam"
    Team      = var.team
  })
}

################################################################################
# Tenant permissions boundary — the maximum privileges any tenant role can
# ever have, regardless of what managed policies get attached. The operator is
# only allowed to create/modify tenant roles that carry this boundary, so a
# Platform CR cannot escalate a tenant role beyond this ceiling.
################################################################################

locals {
  # The tags the operator sets on every role it mints, at CreateRole and never
  # after: they say whose role it is. The kill switch's platform.nanohype.dev/*
  # tags are not among them and stay writable.
  tenant_identity_tag_keys = ["PlatformId", "Tenant", "Team", "Persona", "Component"]

  # Every role the operator mints: tenant roles (by path and by name), the
  # session role, and the scheduler-invoke roles.
  operator_minted_role_arns = [
    local.tenant_role_arn,
    local.tenant_role_name_arn,
    local.platform_session_role_arn,
    "arn:${local.partition}:iam::${local.account_id}:role/*-scheduler-invoke",
  ]

  # The tenant ceiling's data-plane actions on resources AWS can evaluate
  # aws:ResourceTag for: DynamoDB tables and indexes, SQS queues, Secrets Manager
  # secrets, KMS keys, CloudWatch Logs groups and streams, S3 buckets and objects,
  # EventBridge Scheduler schedules, and Bedrock application inference profiles
  # (docs.aws.amazon.com/service-authorization/latest/reference/). Where a request
  # carries no resource tag, the deny's Null guard keeps it from applying, so an
  # action listed here never denies more than it can see.
  tenant_tag_scoped_actions = [
    "dynamodb:GetItem",
    "dynamodb:PutItem",
    "dynamodb:UpdateItem",
    "dynamodb:DeleteItem",
    "dynamodb:Query",
    "dynamodb:BatchGetItem",
    "dynamodb:BatchWriteItem",
    "sqs:SendMessage",
    "sqs:ReceiveMessage",
    "sqs:DeleteMessage",
    "sqs:GetQueueAttributes",
    "sqs:GetQueueUrl",
    "sqs:ChangeMessageVisibility",
    "secretsmanager:GetSecretValue",
    "secretsmanager:DescribeSecret",
    "kms:Encrypt",
    "kms:Decrypt",
    "kms:GenerateDataKey",
    "kms:DescribeKey",
    "logs:CreateLogGroup",
    "logs:CreateLogStream",
    "logs:PutLogEvents",
    "s3:GetObject",
    "s3:PutObject",
    "s3:DeleteObject",
    "s3:ListBucket",
    "scheduler:CreateSchedule",
    "scheduler:GetSchedule",
    "scheduler:UpdateSchedule",
    "scheduler:DeleteSchedule",
    "bedrock:InvokeModel",
    "bedrock:InvokeModelWithResponseStream",
    "bedrock:Converse",
    "bedrock:ConverseStream",
  ]
}

resource "aws_iam_policy" "tenant_boundary" {
  name        = "${local.role_name_prefix}-tenant-boundary"
  path        = "/eks-agent-platform/"
  description = "Permissions boundary ceiling for eks-agent-platform tenant roles"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        # The tenant role serves every workload class in a Platform's
        # namespace: the app's chart pods and AgentFleet pods, both running as
        # the operator-created tenant-runtime SA bound to this role by a Pod
        # Identity association, their substrate access granted through the
        # operator-generated datastore-access + capability-access policies. The
        # ceiling therefore covers the union of
        # substrate services those workloads touch — DynamoDB stores, SQS
        # queues, SES sends, EventBridge Scheduler CRUD, KMS envelope
        # encryption — on top of the Bedrock + telemetry core. Actual grants
        # are resource-scoped in the attached policies; this is only the cap.
        Sid    = "TenantWorkloadCeiling"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
          "bedrock:Converse",
          "bedrock:ConverseStream",
          "bedrock:ApplyGuardrail",
          "bedrock:GetGuardrail",
          "dynamodb:GetItem",
          "dynamodb:PutItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:BatchGetItem",
          "dynamodb:BatchWriteItem",
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:ListBucket",
          "secretsmanager:GetSecretValue",
          "secretsmanager:DescribeSecret",
          "ses:SendEmail",
          "ses:SendRawEmail",
          "ses:GetSendQuota",
          "scheduler:CreateSchedule",
          "scheduler:GetSchedule",
          "scheduler:UpdateSchedule",
          "scheduler:DeleteSchedule",
          "sqs:SendMessage",
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes",
          "sqs:GetQueueUrl",
          "sqs:ChangeMessageVisibility",
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey",
          "logs:CreateLogStream",
          "logs:CreateLogGroup",
          "logs:PutLogEvents",
          "cloudwatch:PutMetricData",
          "xray:PutTraceSegments",
          "xray:PutTelemetryRecords",
          "athena:StartQueryExecution",
          "athena:GetQueryExecution",
          "athena:GetQueryResults",
        ]
        Resource = "*"
      },
      {
        # EventBridge Scheduler targets fire through a scheduler-invoke role the
        # operator mints from spec.identity.capabilities; CreateSchedule requires
        # iam:PassRole on it. Cap that pass to scheduler-invoke roles handed
        # to the Scheduler service — nothing else, nowhere else.
        Sid      = "SchedulerInvokeRolePass"
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = "arn:${local.partition}:iam::${local.account_id}:role/*-scheduler-invoke"
        Condition = {
          StringEquals = {
            "iam:PassedToService" = "scheduler.amazonaws.com"
          }
        }
      },
      {
        # Hard ceiling: no tenant role may ever touch org/account settings
        # or assume another role — the privilege-escalation vectors.
        Sid    = "DenyEscalation"
        Effect = "Deny"
        Action = [
          "organizations:*",
          "account:*",
          "sts:AssumeRole",
        ]
        Resource = "*"
      },
      {
        # A tenant reaches a model only through an inference profile, whatever
        # grant its role carries, extraPolicyArns included. Bedrock sets
        # bedrock:InferenceProfileArn on the foundation-model check of a call
        # made through a profile and leaves it absent on a direct call, which
        # this refuses.
        Sid    = "DenyFoundationModelsOutsideInferenceProfiles"
        Effect = "Deny"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
          "bedrock:Converse",
          "bedrock:ConverseStream",
        ]
        Resource = "arn:${local.partition}:bedrock:*::foundation-model/*"
        Condition = {
          Null = {
            "bedrock:InferenceProfileArn" = "true"
          }
        }
      },
      {
        # IAM is denied wholesale except on scheduler-invoke roles, where the
        # Allow above (PassRole, scheduler.amazonaws.com only) sets the
        # ceiling. NotResource keeps the deny airtight for every other IAM
        # surface — a tenant role can never mint, modify, or read identities.
        Sid         = "DenyIamOutsideSchedulerInvokePass"
        Effect      = "Deny"
        Action      = ["iam:*"]
        NotResource = "arn:${local.partition}:iam::${local.account_id}:role/*-scheduler-invoke"
      },
      ], var.enforce_bedrock_guardrail ? [
      {
        # With the guardrail enforced, no tenant model call goes without it,
        # whatever grant the role carries, extraPolicyArns included. ArnNotLike
        # also holds when the call names no guardrail at all: a negated operator
        # is true when its key is absent. Resource "*" reaches the inference-
        # profile check as well as the model's.
        Sid    = "DenyModelCallsWithoutThePlatformGuardrail"
        Effect = "Deny"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
          "bedrock:Converse",
          "bedrock:ConverseStream",
        ]
        Resource = "*"
        Condition = {
          ArnNotLike = {
            "bedrock:GuardrailIdentifier" = local.bedrock_guardrail_versions
          }
        }
      },
      ] : [], var.enforce_tenant_tags ? [
      {
        # With tenant tags enforced, a role the operator minted reaches no
        # resource another Platform owns, whatever grant it carries,
        # extraPolicyArns included. A Platform's resources carry its PlatformId
        # (tenant-substrate stamps <cluster>-<platform> on every datastore, the
        # value the operator stamps on the role), so a resource tagged with any
        # other is refused. The Null guard limits the deny to resources that
        # carry the tag: shared, untagged ones (models, the guardrail, the
        # artifacts bucket) stay reachable through the grants that name them.
        Sid      = "DenyOtherPlatformsResources"
        Effect   = "Deny"
        Action   = local.tenant_tag_scoped_actions
        Resource = "*"
        Condition = {
          StringNotEquals = {
            "aws:ResourceTag/PlatformId" = "$${aws:PrincipalTag/PlatformId}"
          }
          Null = {
            "aws:ResourceTag/PlatformId" = "false"
          }
        }
      },
    ] : [])
  })

  tags = local.tags
}

################################################################################
# Tenant baseline managed policy — attached to every tenant role by the
# operator (TenantBaselinePolicyARN). The minimal common grant: invoke Bedrock
# through guardrails + ship logs/traces. Per-tenant extras (databases, buckets,
# queues, caches, streams, plus SES / EventBridge Scheduler) are generated by
# the operator from Platform.spec.datastores + spec.identity.capabilities as
# scoped inline policies, always under the boundary above.
################################################################################

resource "aws_iam_policy" "tenant_baseline" {
  name        = "${local.role_name_prefix}-tenant-baseline"
  path        = "/eks-agent-platform/"
  description = "Baseline policy attached to every eks-agent-platform tenant role"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      # Omitted, not widened, when the allowlist is empty: a statement is only
      # emitted when there is something to scope it to. An Allow with an empty
      # Resource list is not valid IAM, and an Allow with Resource=["*"] is the
      # opposite of what an empty allowlist asks for.
      length(local.bedrock_baseline_model_arns) == 0 || var.enforce_bedrock_guardrail ? [] : [
        {
          Sid    = "BedrockInvoke"
          Effect = "Allow"
          Action = [
            "bedrock:InvokeModel",
            "bedrock:InvokeModelWithResponseStream",
            "bedrock:Converse",
            "bedrock:ConverseStream",
          ]
          Resource = local.bedrock_baseline_profile_arns
        },
      ],
      # With the guardrail enforced, the same grant in place of the one above,
      # only for a call naming one of the guardrail's numbered versions. A
      # statement of its own shape, so in a conditional of its own.
      length(local.bedrock_baseline_model_arns) == 0 || !var.enforce_bedrock_guardrail ? [] : [
        {
          Sid    = "BedrockInvoke"
          Effect = "Allow"
          Action = [
            "bedrock:InvokeModel",
            "bedrock:InvokeModelWithResponseStream",
            "bedrock:Converse",
            "bedrock:ConverseStream",
          ]
          Resource = local.bedrock_baseline_profile_arns
          Condition = {
            ArnLike = local.bedrock_guardrail_condition
          }
        },
      ],
      # A statement of its own shape, so in a conditional of its own: one
      # conditional's two results must unify to a single type.
      length(local.bedrock_baseline_model_arns) == 0 ? [] : [
        {
          # The models behind those profiles, reached only through one of them.
          # The condition holds on the foundation-model check of a call made
          # through an allowed profile; a direct call carries no profile ARN.
          Sid    = "BedrockInvokeModelsThroughProfiles"
          Effect = "Allow"
          Action = [
            "bedrock:InvokeModel",
            "bedrock:InvokeModelWithResponseStream",
            "bedrock:Converse",
            "bedrock:ConverseStream",
          ]
          Resource = local.bedrock_baseline_model_arns
          Condition = {
            ArnLike = merge(
              { "bedrock:InferenceProfileArn" = local.bedrock_baseline_profile_arns },
              local.bedrock_guardrail_condition,
            )
          }
        },
      ],
      [
        {
          # ApplyGuardrail acts on a guardrail resource, not a model ARN, so it
          # cannot ride on the model-scoped Resource above. Guardrails are minted
          # out-of-band (operator / separate component); scope to this account's
          # guardrails rather than "*".
          Sid      = "BedrockGuardrail"
          Effect   = "Allow"
          Action   = ["bedrock:ApplyGuardrail"]
          Resource = "arn:${local.partition}:bedrock:*:${local.account_id}:guardrail/*"
        },
        {
          Sid    = "Telemetry"
          Effect = "Allow"
          Action = [
            "logs:CreateLogStream",
            "logs:PutLogEvents",
            "xray:PutTraceSegments",
            "xray:PutTelemetryRecords",
          ]
          Resource = "*"
        },
        {
          # The model-artifacts bucket is SSE-KMS with the data CMK, and the
          # operator writes each tenant a bucket-policy grant scoped to
          # tenants/<platform>/*. To read or write those objects the tenant must
          # use the data CMK — but only through S3. The ViaService condition
          # confines this to S3 (the tenant cannot decrypt cmk-data content
          # directly), and the operator's per-prefix bucket policy is the actual
          # tenant boundary. The operator's per-tenant KMS statement does not
          # reach this key: tenant-key-access is an inline policy allowing
          # GenerateDataKey/Decrypt/DescribeKey on exactly one ARN, the tenant's
          # own tenant-substrate key. So this baseline statement is what
          # authorizes the S3 path to the data CMK.
          Sid    = "ModelArtifactsDataKMS"
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:GenerateDataKey",
            "kms:DescribeKey",
          ]
          Resource = var.data_kms_key_arn
          Condition = {
            StringEquals = {
              "kms:ViaService" = "s3.${var.region}.amazonaws.com"
            }
          }
        },
      ],
    )
  })

  tags = local.tags
}

################################################################################
# Operator IRSA role — assumed by the operator pod (SA
# eks-agent-platform/operator). Scoped to manage tenant roles ONLY under the
# tenant path, and only roles carrying the permissions boundary.
################################################################################

data "aws_iam_policy_document" "operator_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${var.oidc_issuer}:sub"
      values   = ["system:serviceaccount:eks-agent-platform:operator"]
    }
    condition {
      test     = "StringEquals"
      variable = "${var.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "operator" {
  name               = "${local.role_name_prefix}-operator"
  path               = "/eks-agent-platform/"
  assume_role_policy = data.aws_iam_policy_document.operator_trust.json
  description        = "IRSA role for the eks-agent-platform operator"

  # Fleet vends pass the vend/hub boundary here — the fleet roles' CreateRole
  # gate requires the operator role to carry the ceiling of whichever role is
  # minting it. Empty = no boundary (direct terragrunt applies).
  permissions_boundary = var.operator_permissions_boundary_arn != "" ? var.operator_permissions_boundary_arn : null

  tags = local.tags
}

resource "aws_iam_role_policy" "operator" {
  name = "operator"
  role = aws_iam_role.operator.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid    = "TenantRoleRead"
        Effect = "Allow"
        Action = [
          "iam:GetRole",
          "iam:DeleteRole",
          "iam:TagRole",
          "iam:UntagRole",
          "iam:ListAttachedRolePolicies",
          "iam:ListRolePolicies",
          "iam:GetRolePolicy",
          "iam:UpdateAssumeRolePolicy",
        ]
        Resource = [local.tenant_role_arn, local.tenant_role_name_arn]
      },
      {
        # Create + modify tenant roles ONLY when they carry the permissions
        # boundary — the privilege-escalation guard.
        Sid    = "TenantRoleWriteWithBoundary"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:AttachRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePolicy",
          "iam:DeleteRolePolicy",
        ]
        Resource = local.tenant_role_arn
        Condition = {
          StringEquals = {
            "iam:PermissionsBoundary" = aws_iam_policy.tenant_boundary.arn
          }
        }
      },
      {
        # Create + manage the EKS Pod Identity associations that bind each
        # tenant's ServiceAccounts to its role: tenant-runtime for the
        # workloads, and <platform>-gateway for the model gateway's Envoy.
        # Scoped to this environment's cluster + its association resources.
        Sid    = "TenantPodIdentityAssociations"
        Effect = "Allow"
        Action = [
          "eks:CreatePodIdentityAssociation",
          "eks:DeletePodIdentityAssociation",
          "eks:DescribePodIdentityAssociation",
          "eks:ListPodIdentityAssociations",
          "eks:UpdatePodIdentityAssociation",
        ]
        Resource = [
          "arn:${local.partition}:eks:${var.region}:${local.account_id}:cluster/${var.cluster_name}",
          "arn:${local.partition}:eks:${var.region}:${local.account_id}:podidentityassociation/${var.cluster_name}/*",
        ]
      },
      {
        # CreatePodIdentityAssociation requires iam:PassRole on the tenant role,
        # constrained to the EKS Pod Identity service principal.
        Sid      = "PassTenantRoleToPodIdentity"
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = local.tenant_role_arn
        Condition = {
          StringEquals = {
            "iam:PassedToService" = "pods.eks.amazonaws.com"
          }
        }
      },
      # No KMS grant-management action (kms:CreateGrant, RevokeGrant, ListGrants)
      # belongs on this role. The operator issues no KMS grants — a tenant's
      # access to its own key is an IAM policy the operator writes
      # (tenant-key-access, naming exactly one key ARN), not a grant it creates.
      # CreateGrant would let the operator change who a key admits without
      # editing the key policy, admitting even a principal in another account,
      # which the data CMK's key policy otherwise refuses. The eks-agent-platform
      # threat model (docs/adr/0003-threat-model.md) relies on that refusal: a
      # bucket-policy grant to another account's principal reads no existing
      # model artifact (attack 4) because the data CMK admits only this account
      # and named services, and the operator holds no grant, key-policy or
      # deletion action that could change who a key admits. Any CreateGrant call
      # from the operator role is therefore anomalous by construction rather
      # than by convention.
      {
        # Read + lifecycle the per-Platform session role. iam:UpdateRole is required
        # for MaxSessionDuration, which is what spec.attribution.sessionRoleMaxDurationSeconds
        # sets — the operator was failing here with AccessDenied on iam:GetRole
        # development-platform-ops-session and every Platform hung in phase=Provisioning.
        Sid    = "PlatformSessionRoleRead"
        Effect = "Allow"
        Action = [
          "iam:GetRole",
          "iam:DeleteRole",
          "iam:TagRole",
          "iam:UntagRole",
          "iam:UpdateRole",
          "iam:UpdateAssumeRolePolicy",
          "iam:ListAttachedRolePolicies",
          "iam:ListRolePolicies",
          "iam:GetRolePolicy",
        ]
        Resource = local.platform_session_role_arn
      },
      {
        # Creating the session role is gated on the permissions boundary, exactly as
        # tenant role creation is. The operator may mint a role a human then assumes;
        # it must never be able to mint one that outranks the boundary. An unbounded
        # iam:CreateRole here would be a privilege-escalation path straight through
        # the operator.
        Sid    = "PlatformSessionRoleWriteWithBoundary"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:AttachRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePolicy",
          "iam:DeleteRolePolicy",
        ]
        Resource = local.platform_session_role_arn
        Condition = {
          StringEquals = {
            "iam:PermissionsBoundary" = aws_iam_policy.tenant_boundary.arn
          }
        }
      },
      {
        # Read + lifecycle the per-Platform EventBridge Scheduler invoke role
        # (<env>-<platform>-scheduler-invoke), minted for a Platform that declares
        # the eventBridgeScheduler capability. detachAndDeleteRole walks the
        # attached + inline policies before DeleteRole, so those list/get verbs are
        # required alongside the assume-policy update.
        Sid    = "SchedulerInvokeRoleRead"
        Effect = "Allow"
        Action = [
          "iam:GetRole",
          "iam:DeleteRole",
          "iam:TagRole",
          "iam:UntagRole",
          "iam:ListAttachedRolePolicies",
          "iam:ListRolePolicies",
          "iam:GetRolePolicy",
          "iam:UpdateAssumeRolePolicy",
        ]
        Resource = "arn:${local.partition}:iam::${local.account_id}:role/*-scheduler-invoke"
      },
      {
        # Minting the invoke role is gated on the tenant permissions boundary,
        # exactly as tenant + session role creation is — the operator may never
        # mint a role that outranks the boundary. The operator generates the role's
        # trust (scheduler.amazonaws.com, scoped to the tenant's schedule prefix)
        # and its sqs:SendMessage inline policy from spec.identity.capabilities +
        # the tenant's queue datastores. The -scheduler-invoke name is what the
        # SchedulerInvokeRolePass tenant-boundary statement keys its PassRole
        # allow-list on, so the tenant can pass this role to the Scheduler service.
        Sid    = "SchedulerInvokeRoleWriteWithBoundary"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:AttachRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePolicy",
          "iam:DeleteRolePolicy",
        ]
        Resource = "arn:${local.partition}:iam::${local.account_id}:role/*-scheduler-invoke"
        Condition = {
          StringEquals = {
            "iam:PermissionsBoundary" = aws_iam_policy.tenant_boundary.arn
          }
        }
      },
      {
        # The Platform controller calls ensureBucketPolicy() on the model-artifacts
        # bucket on every reconcile: it reads the current bucket policy and writes
        # back one granting each Platform's tenant roles access to their own prefix.
        # Without these verbs every reconcile failed with AccessDenied on
        # s3:GetBucketPolicy and the Platform never left phase=Provisioning.
        #
        # Bucket-policy verbs only, and only on the model-artifacts bucket this
        # component owns for the operator to manage. Object-level access is
        # deliberately NOT granted — the operator brokers the bucket policy, it
        # does not read or write object contents; the tenant roles it writes the
        # policy for do that. The eval-reports bucket policy is terraform-owned
        # and static, so it is intentionally absent from this Resource list.
        #
        # DeleteBucketPolicy, not merely Put: when the LAST Platform is finalized,
        # its statements are the only ones on the bucket — a single-tenant install
        # has exactly one Platform — so removing them leaves no policy at all. S3
        # will not let that be expressed as an empty statement list
        # (MalformedPolicy: Statement is empty!). The operator must therefore
        # DELETE the policy (see eks-agent-platform platform_kms_s3.go). Without
        # this permission the finalizer 403s instead of 400s, which is the same
        # outcome: it retries forever, the Platform hangs in Terminating, and
        # rackctl destroy stalls on platforms.platform.nanohype.dev did not finalize.
        Sid    = "ArtifactBucketPolicy"
        Effect = "Allow"
        Action = [
          "s3:GetBucketPolicy",
          "s3:PutBucketPolicy",
          "s3:DeleteBucketPolicy",
        ]
        Resource = [
          aws_s3_bucket.model_artifacts.arn,
        ]
      },
      {
        # A tenant declaring the eventBridgeScheduler capability gets a schedule
        # group of its own, because the group — not a name prefix — is what makes
        # its grant exact: a schedule ARN is schedule/<group>/<name>, so naming
        # the group matches a whole path segment, while a prefix inside the shared
        # `default` group spans any tenant whose name is a hyphen-prefix of
        # another's.
        #
        # Create, read and tag only. Deleting a schedule group deletes every
        # schedule in it, and those are written by the tenant at runtime — the
        # same reason this role holds no delete on any datastore. Reading a
        # group's tags lets the operator converge them on reconcile, so a group
        # created before it tagged groups with the cluster-qualified PlatformId
        # is brought to it. Scoped by name prefix to the environment, which is as
        # narrow as it can be: the tenant token is not known when this policy is
        # written. On a cluster a fleet bootstrap mints, the vend or hub boundary
        # caps this role, and its OperatorScheduleGroupsCeiling admits the same
        # four calls.
        Sid    = "TenantScheduleGroup"
        Effect = "Allow"
        Action = [
          "scheduler:GetScheduleGroup",
          "scheduler:CreateScheduleGroup",
          "scheduler:TagResource",
          "scheduler:ListTagsForResource",
        ]
        Resource = "arn:${local.partition}:scheduler:${var.region}:${local.account_id}:schedule-group/${var.environment}-*"
      },
      {
        Sid    = "SSMRead"
        Effect = "Allow"
        Action = [
          "ssm:GetParameter",
          "ssm:GetParameters",
          "ssm:GetParametersByPath",
        ]
        Resource = "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/eks-agent-platform/*"
      },
      {
        Sid      = "KillSwitchEvents"
        Effect   = "Allow"
        Action   = ["events:PutEvents"]
        Resource = "arn:${local.partition}:events:${var.region}:${local.account_id}:event-bus/*"
      },
      {
        # Read-only access to this cluster's Amazon Managed Prometheus workspace,
        # for the SLO reconciler's burn-rate windows. Query-side only — the
        # OpenTelemetry gateway owns remote-write, and the operator never writes
        # a series. Wildcarded across workspaces in this account and region for
        # the same reason KillSwitchEvents is: the workspace is minted by a
        # sibling component whose ARN is not resolvable when this policy is
        # built, and the account/region bound is the meaningful boundary.
        Sid    = "AMPQuery"
        Effect = "Allow"
        Action = [
          "aps:QueryMetrics",
          "aps:GetLabels",
          "aps:GetSeries",
          "aps:GetMetricMetadata",
        ]
        Resource = "arn:${local.partition}:aps:${var.region}:${local.account_id}:workspace/*"
      },
      ], var.enforce_tenant_tags ? [
      {
        # The boundary's tag deny trusts aws:PrincipalTag/PlatformId, so the
        # operator may not create a role it mints without one.
        Sid      = "DenyMintedRolesWithoutPlatformId"
        Effect   = "Deny"
        Action   = ["iam:CreateRole"]
        Resource = local.operator_minted_role_arns
        Condition = {
          Null = {
            "aws:RequestTag/PlatformId" = "true"
          }
        }
      },
      ] : [], var.enforce_tenant_tags ? [
      {
        # Nor change or remove a minted role's identity tags afterwards, which
        # would move it into another Platform. A role being created has no tags
        # yet, so the Null guard leaves CreateRole's own tagging alone; the kill
        # switch's platform.nanohype.dev/* tags are not identity keys and stay
        # writable.
        Sid      = "DenyRetaggingMintedRoleIdentity"
        Effect   = "Deny"
        Action   = ["iam:TagRole", "iam:UntagRole"]
        Resource = local.operator_minted_role_arns
        Condition = {
          "ForAnyValue:StringEquals" = {
            "aws:TagKeys" = local.tenant_identity_tag_keys
          }
          Null = {
            "aws:ResourceTag/PlatformId" = "false"
          }
        }
      },
    ] : [])
  })
}

################################################################################
# SSM parameters the operator reads at startup
# (/eks-agent-platform/<cluster-name>/agent-iam/*).
################################################################################

resource "aws_ssm_parameter" "operator_role_arn" {
  name  = "${local.ssm_prefix}/operator_role_arn"
  type  = "String"
  value = aws_iam_role.operator.arn
  tags  = local.tags
}

# Published alongside the ARN so consumers that must attach a policy to the
# operator role (e.g. the cost-pipeline operator-read grant) or name it in an
# inline policy can resolve the role name without parsing the ARN.
resource "aws_ssm_parameter" "operator_role_name" {
  name  = "${local.ssm_prefix}/operator_role_name"
  type  = "String"
  value = aws_iam_role.operator.name
  tags  = local.tags
}

resource "aws_ssm_parameter" "tenant_iam_path" {
  name  = "${local.ssm_prefix}/tenant_iam_path"
  type  = "String"
  value = local.tenant_role_path
  tags  = local.tags
}

resource "aws_ssm_parameter" "tenant_baseline_policy_arn" {
  name  = "${local.ssm_prefix}/tenant_baseline_policy_arn"
  type  = "String"
  value = aws_iam_policy.tenant_baseline.arn
  tags  = local.tags
}

resource "aws_ssm_parameter" "tenant_permissions_boundary_arn" {
  name  = "${local.ssm_prefix}/tenant_permissions_boundary_arn"
  type  = "String"
  value = aws_iam_policy.tenant_boundary.arn
  tags  = local.tags
}

# The account guardrail, for the operator: the id and numbered version it names
# on a model route that names no guardrail of its own. Published here, under the
# cluster's prefix the operator reads, rather than read from the environment's
# bedrock-guardrail prefix, so every key the operator takes from landing-zone
# comes from this component.
resource "aws_ssm_parameter" "guardrail_id" {
  count = var.bedrock_guardrail_id != "" ? 1 : 0

  name  = "${local.ssm_prefix}/guardrail_id"
  type  = "String"
  value = var.bedrock_guardrail_id
  tags  = local.tags

  lifecycle {
    precondition {
      condition     = var.bedrock_guardrail_version != ""
      error_message = "bedrock_guardrail_id is set without bedrock_guardrail_version: the operator needs both to name the guardrail on a model call."
    }
  }
}

resource "aws_ssm_parameter" "guardrail_version" {
  count = var.bedrock_guardrail_version != "" ? 1 : 0

  name  = "${local.ssm_prefix}/guardrail_version"
  type  = "String"
  value = var.bedrock_guardrail_version
  tags  = local.tags

  lifecycle {
    precondition {
      condition     = var.bedrock_guardrail_id != ""
      error_message = "bedrock_guardrail_version is set without bedrock_guardrail_id: the operator needs both to name the guardrail on a model call."
    }
  }
}
