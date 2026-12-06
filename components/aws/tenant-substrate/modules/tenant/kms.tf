################################################################################
# Per-tenant customer-managed key
################################################################################
#
# One CMK per tenant, minted whether or not the tenant declares a datastore. The
# key is the tenant's own cryptographic boundary, and three consumers need it to
# be tenant-scoped rather than shared:
#
#   1. Envelope encryption in the application. A tenant storing per-user OAuth
#      tokens calls GenerateDataKey/Decrypt directly. The agent-iam baseline
#      cannot serve that: its only KMS statement is scoped to the model-artifacts
#      key AND conditioned on kms:ViaService = s3, so a direct call is denied even
#      on the key it names. Without a tenant key the only route to a key is a
#      hand-written policy through extraPolicyArns — the escape hatch the
#      datastore vocabulary exists to remove.
#
#   2. The RDS-managed master secret. Encrypting it with the tenant's own key
#      means a cross-tenant read fails at decrypt even if a Secrets Manager
#      statement is over-broad — defence in depth behind the exact-ARN scoping
#      the operator applies.
#
#   3. The cache's AUTH token, which cache.tf stores in Secrets Manager under
#      this key, so only a principal that may use the key can connect.
#
# The key policy keeps the statement AWS's default policy carries: the account
# root holds kms:*, so identity policies in this account authorize the key's
# use. That is how the deployer creates the RDS-managed secret (RDS needs
# kms:DescribeKey, Decrypt, GenerateDataKey and CreateGrant from whoever names
# the key) and writes the AUTH token, and how a tenant reaches the key: through
# the operator's tenant-key-access inline policy, which allows
# GenerateDataKey/Decrypt/DescribeKey on this one ARN and nothing else.
#
# It adds one Deny: no identity the operator mints for another Platform may use
# this key, whatever its identity policies allow — a KMS statement on "*"
# attached to another tenant's role through extraPolicyArns, for example. The
# operator mints two per Platform, matching agent-iam's tenant_role_path and
# platform_session_role_arn: <cluster>-<platform>-tenant under
# /eks-agent-platform/tenants/, and <cluster>-<platform>-session at the root
# path. The Deny covers both shapes and exempts this Platform's two by exact
# ARN; a prefix would let a tenant named "a-b" through on tenant "a"'s key.
#
# aws:PrincipalArn carries the role's ARN, path included, for a role session,
# and Secrets Manager uses a key on behalf of the caller, so the Deny holds for
# a GetSecretValue on this tenant's secrets as well as for a direct call. The
# admins, the deployer, the operator and the AWS services carry neither shape,
# so it never applies to them. A third kind of identity the operator puts under
# the tenant path is refused every tenant key until it is named here.
#
# Deliberately NOT re-keyed onto here: the object stores (SSE-S3) and Aurora
# storage (the AWS-managed RDS key). Both are already encrypted at rest, moving
# them is a replace-and-restore rather than an edit, and neither is reached by a
# direct KMS call from application code. Scope this key to what needs a
# tenant-owned key.

data "aws_partition" "current" {}

locals {
  iam_arn_prefix = "arn:${data.aws_partition.current.partition}:iam::${var.account_id}"

  own_tenant_role_arn  = "${local.iam_arn_prefix}:role/eks-agent-platform/tenants/${var.cluster_name}-${var.tenant_id}-tenant"
  own_session_role_arn = "${local.iam_arn_prefix}:role/${var.cluster_name}-${var.tenant_id}-session"
}

resource "aws_kms_key" "tenant" {
  description = "Tenant-owned key for ${local.prefix} — application envelope encryption, the RDS-managed master secret and the cache AUTH token"

  # Rotation is free correctness here: nothing pins a key version, and every
  # consumer resolves the key by ARN.
  enable_key_rotation = true

  # Long enough that an accidental destroy is recoverable through a support
  # window, short enough that a real teardown completes in a sprint.
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableIAMPolicies"
        Effect    = "Allow"
        Principal = { AWS = "${local.iam_arn_prefix}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "DenyOtherPlatformsIdentities"
        Effect    = "Deny"
        Principal = { AWS = "*" }
        Action    = "kms:*"
        Resource  = "*"
        Condition = {
          ArnLike = {
            "aws:PrincipalArn" = [
              "${local.iam_arn_prefix}:role/eks-agent-platform/tenants/*",
              "${local.iam_arn_prefix}:role/${var.cluster_name}-*-session",
            ]
          }
          ArnNotEquals = {
            "aws:PrincipalArn" = [local.own_tenant_role_arn, local.own_session_role_arn]
          }
        }
      },
    ]
  })

  tags = merge(local.tenant_tags, { Name = "${local.prefix}-tenant" })
}

resource "aws_kms_alias" "tenant" {
  name          = "alias/${local.prefix}-tenant"
  target_key_id = aws_kms_key.tenant.key_id
}
