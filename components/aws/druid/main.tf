data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  # The boundary every tenant's workload identities carry. Empty means none, which
  # IAM must receive as null rather than as an empty string.
  permissions_boundary = var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null

  tags = merge(var.tags, {
    Component = "druid"
    Team      = var.team
  })
}

module "tenant" {
  for_each = var.tenants
  source   = "./modules/tenant"

  environment           = var.environment
  region                = var.region
  account_id            = local.account_id
  tenant_id             = each.key
  tenant_config         = each.value
  vpc_id                = var.network.vpc_id
  private_subnets       = var.network.private_subnet_ids
  availability_zones    = sort(distinct(var.network.private_subnet_azs))
  node_sg_id            = var.node_sg_id
  cluster_name          = var.cluster_name
  force_destroy_buckets = var.force_destroy_buckets
  backup_policy         = var.backup_policy
  permissions_boundary  = local.permissions_boundary
  tags                  = local.tags
}
