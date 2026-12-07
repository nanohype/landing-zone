################################################################################
# Envoy AI Gateway seeds
################################################################################

# Envoy AI Gateway encrypts two kinds of id it hands out with a per-cluster seed:
# MCP session ids, and the ids of the Files and Batch objects it stores. A gateway
# holding a different seed cannot read them back, so each seed is made once per
# cluster, kept for the cluster's life and never rotated in place: a new one would
# void every live MCP session and every file and batch id already issued.
# eks-gitops' catalog reads both through its one ClusterSecretStore, under these
# names, with the external-secrets Pod Identity role, which already reads secret:*.
#
# Neither value reaches a plan file or state. The 64 random characters are
# ephemeral, and the secret version takes them through secret_string_wo, which
# OpenTofu sends to AWS and does not record. secret_string_wo_version stays 1, so
# the value is written when the version is created and never again: each later
# apply draws a fresh string and discards it unsent.
#
# Made in the same apply that stamps eks-agent-platform/enabled onto the cluster
# Secret (bootstrap.tf), under the same switch.
#
# With no recovery window, an apply that turns that switch off, or renames the
# cluster, deletes both seeds at once and for good, and every id they encrypted
# with them (README.md, Envoy AI Gateway seeds).

locals {
  ai_gateway_seeds = var.enable_agent_platform ? toset(["mcp-session", "file-id"]) : toset([])
}

ephemeral "random_password" "ai_gateway_seed" {
  for_each = local.ai_gateway_seeds

  length  = 64
  special = false
}

resource "aws_secretsmanager_secret" "ai_gateway_seed" {
  for_each = local.ai_gateway_seeds

  name        = "${var.cluster_name}-ai-gateway-${each.key}-seed"
  description = "Envoy AI Gateway's ${each.key == "mcp-session" ? "MCP session" : "Files and Batch id"} encryption seed for ${var.cluster_name}. Made once and never rotated in place: a new seed voids every id the old one encrypted."
  # As the catalog's other cluster-scoped secrets (managed-monitoring's
  # <cluster_name>-grafana-token): a cluster torn down and rebuilt under the same
  # name must not collide with a secret AWS still holds for recovery.
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "ai_gateway_seed" {
  for_each = local.ai_gateway_seeds

  secret_id                = aws_secretsmanager_secret.ai_gateway_seed[each.key].id
  secret_string_wo         = jsonencode({ seed = ephemeral.random_password.ai_gateway_seed[each.key].result })
  secret_string_wo_version = 1
}
