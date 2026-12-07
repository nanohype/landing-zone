# shared-network — the owner side of the cross-account adopt topology.
#
# A central network-owner account runs this component to build one shared VPC per
# environment: it draws an IPAM-allocated CIDR, builds the full private endpoint set (via
# the same module the create-mode `network` component uses), runs egress (local NAT or a
# transit gateway to a central egress hub), stamps the ELB role tags, and RAM-shares its
# subnets to one or more workload accounts. Each workload account then runs `network` in
# adopt mode against these subnet IDs and a `cluster` with stamp_subnet_tags = false.
#
# The seam this closes: a participant account cannot tag, endpoint, or egress a VPC it does
# not own. Everything a participant cannot do for itself, the owner does here — which is why
# the owner-side contract (checks.tf + README.md) is load-bearing: the participant's adopt
# preflight can observe default egress from its side, but it cannot DescribeVpcEndpoints on
# foreign interface endpoints and cannot see the S3 gateway route (the provider's route-table
# data sources omit VPC endpoint routes), so endpoint completeness, the S3 gateway path
# included, rides this component's own contract.

# Two selection paths, one data source. By default the subnets take the first max_azs zones
# the region returns, by name, as they always have. The zone-name filter matches every zone
# in var.region, so the default result set (and every existing VPC's zones) is unchanged; it
# is what closes the lookup to this region for CKV_AWS_394. Setting availability_zone_ids
# opts into the zone-ID path: a second filter narrows the set to those IDs, and subnets are
# built in the allowlist's order. An ID names the same physical zone in every account, so
# that is the path that lines owner and workload VPCs up across accounts. The postcondition
# fails the plan when the result cannot supply max_azs zones (or a pinned ID is missing),
# instead of letting a shorter list reach the subnet carving.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "zone-name"
    values = ["${var.region}*"]
  }

  dynamic "filter" {
    for_each = local.pin_zone_ids ? [1] : []
    content {
      name   = "zone-id"
      values = local.pinned_zone_ids
    }
  }

  lifecycle {
    postcondition {
      condition     = length(self.names) >= var.max_azs && alltrue([for id in local.pinned_zone_ids : contains(self.zone_ids, id)])
      error_message = "the availability zones available in ${var.region} (${join(", ", self.zone_ids)}) cannot supply max_azs = ${var.max_azs}${local.pin_zone_ids ? " from availability_zone_ids (${join(", ", local.pinned_zone_ids)})" : ""}. Lower max_azs or set availability_zone_ids to zone IDs this account offers (aws ec2 describe-availability-zones --query 'AvailabilityZones[].ZoneId')."
    }
  }
}

# The org IPAM env sub-pool, discovered by the tag org-networking stamps on it
# (org-ipam-<environment>). Skipped when ipam_pool_id is pinned explicitly. A pool shared in
# over RAM from the management account is visible to this account's IPAM and discoverable
# here. The postcondition asserts the tag resolves to exactly one pool: a zero-match (the
# pool is not shared to this account yet, or — since AWS RAM does not always surface an
# owner's tags to participant accounts — the org-ipam tag is not visible cross-account) and
# an ambiguous multi-match both fail the plan with a clear, actionable message instead of the
# raw null-attribute error a bare one().id would throw on an empty result.
data "aws_vpc_ipam_pools" "env" {
  count = var.ipam_pool_id == "" ? 1 : 0

  filter {
    name   = "tag:Name"
    values = ["org-ipam-${var.environment}"]
  }

  lifecycle {
    postcondition {
      condition     = length(self.ipam_pools) == 1
      error_message = "IPAM pool discovery for org-ipam-${var.environment} matched ${length(self.ipam_pools)} pools, expected exactly 1. The org env sub-pool is RAM-shared to this network-owner account by org-networking — confirm it is shared to this account, or set ipam_pool_id explicitly to pin the pool. Note: AWS RAM does not always surface an owner's tags to participant accounts, so tag discovery can find zero pools even when the pool is shared; the ipam_pool_id override is the escape hatch for that case."
    }
  }
}

locals {
  # The postcondition on data.aws_vpc_ipam_pools.env guarantees exactly one pool before this
  # is evaluated, so one().id resolves cleanly on the discovery path.
  ipam_pool_id = var.ipam_pool_id != "" ? var.ipam_pool_id : one(data.aws_vpc_ipam_pools.env[0].ipam_pools).id

  # Zone-ID pinning is opt-in. Unset, pinned_zone_ids is empty and the name path below runs.
  pin_zone_ids    = length(var.availability_zone_ids) > 0
  pinned_zone_ids = local.pin_zone_ids ? slice(var.availability_zone_ids, 0, var.max_azs) : []

  # Pinned: this account's names for the pinned IDs, in the allowlist's order (names and
  # zone_ids are parallel lists, so zipping them maps ID to name). Unpinned: the first
  # max_azs names the region returns — the selection every existing VPC was built with.
  zone_name_by_id = zipmap(data.aws_availability_zones.available.zone_ids, data.aws_availability_zones.available.names)
  azs             = local.pin_zone_ids ? [for id in local.pinned_zone_ids : local.zone_name_by_id[id]] : slice(data.aws_availability_zones.available.names, 0, var.max_azs)

  # AZ IDs parallel to local.azs. Names (us-east-1a) map to different physical zones per
  # account; IDs (use1-az1) are the only cross-account-stable zone identifier — which is
  # exactly what a cross-account subnet consumer must pin on. Pinned, they are the allowlist
  # itself; unpinned, names and zone_ids are parallel lists, so the same slice lines them
  # up. Subnets
  # are built one-per-AZ across local.azs in order, so subnet i sits in az_ids[i].
  az_ids = local.pin_zone_ids ? local.pinned_zone_ids : slice(data.aws_availability_zones.available.zone_ids, 0, var.max_azs)

  # The subnet-carving base is the pinned IPAM CIDR, never the raw preview. An IPAM-drawn
  # VPC CIDR is unknown at plan, so subnets can't be carved off the VPC's computed
  # cidr_block. terraform_data.ipam_cidr_pin freezes the previewed block in state at first
  # apply so the base stays fixed across day-2 plans — the carved subnets line up with the
  # block the module actually allocated, not whatever the pool would preview next.
  subnet_base_cidr = terraform_data.ipam_cidr_pin.output

  # The boundary the flow-log delivery role carries. Empty means none, which IAM
  # must receive as null rather than as an empty string.
  permissions_boundary = var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null

  tags = merge(var.tags, {
    Component = "shared-network"
    Team      = var.team
  })
}

################################################################################
# IPAM CIDR preview + pin
################################################################################

# The preview is the next CIDR the pool would allocate for this netmask. It is not a
# reservation, and it re-evaluates on every plan — so once the VPC has allocated the
# previewed block, the next plan previews the following free CIDR.
data "aws_vpc_ipam_preview_next_cidr" "this" {
  ipam_pool_id   = local.ipam_pool_id
  netmask_length = var.ipam_netmask_length
}

# Pin the preview in state so the subnet-carving base never moves after the first apply.
# Carving straight off the data source would shift every subnet to a destructive
# replacement on the next plan (the new CIDRs don't even fit the VPC's already-allocated
# block, so the replacement can't apply — terraform-aws-modules/vpc#980, and this repo's
# scheduled drift detection would trip on it immediately). ignore_changes freezes input at
# the first applied value, so output — the carving base — stays put regardless of what the
# preview returns on later plans. A single-writer IaC flow is the assumed model, matching
# the org's per-account, per-environment VPC ownership.
resource "terraform_data" "ipam_cidr_pin" {
  input = data.aws_vpc_ipam_preview_next_cidr.this.cidr

  lifecycle {
    ignore_changes = [input]
  }
}

################################################################################
# Shared VPC
################################################################################

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = "${var.environment}-shared-vpc"

  # CIDR is always drawn from the org IPAM pool: a shared VPC that adopting accounts and
  # (optionally) a transit gateway route into must hold a non-overlapping, IPAM-governed
  # prefix. cidr must be null when the module allocates from a pool.
  cidr                = null
  use_ipam_pool       = true
  ipv4_ipam_pool_id   = local.ipam_pool_id
  ipv4_netmask_length = var.ipam_netmask_length

  azs = local.azs

  public_subnets  = [for i, az in local.azs : cidrsubnet(local.subnet_base_cidr, 8, i)]
  private_subnets = [for i, az in local.azs : cidrsubnet(local.subnet_base_cidr, 8, i + 10)]

  # Centralized egress routes private traffic out through the transit gateway (see tgw.tf),
  # so there are no NAT gateways. Otherwise the module places either a single shared NAT
  # (nat_gateways = 1) or one NAT per AZ (nat_gateways = max_azs). The upstream module ties
  # NAT-gateway count to subnet count — one shared NAT or one per AZ, never an arbitrary
  # in-between number — so those are the only two counts it can honor. nat_gateways' own
  # validation rejects an in-between value rather than letting the module silently round it up.
  enable_nat_gateway     = !var.centralized_egress
  single_nat_gateway     = var.nat_gateways == 1
  one_nat_gateway_per_az = var.nat_gateways == var.max_azs

  enable_dns_hostnames = true
  enable_dns_support   = true

  # ELB role tags only — the cluster-agnostic convention. See subnet_tags.tf for why there
  # is deliberately NO kubernetes.io/cluster/<cluster> ownership tag here.
  public_subnet_tags  = local.public_subnet_role_tags
  private_subnet_tags = local.private_subnet_role_tags

  tags = local.tags
}

################################################################################
# VPC Flow Logs (owner logs the shared VPC on behalf of every adopting account)
################################################################################

module "vpc_flow_logs" {
  source = "../../../modules/aws/vpc-flow-logs"

  count = var.enable_flow_logs ? 1 : 0

  vpc_id               = module.vpc.vpc_id
  log_group_name       = "/aws/vpc-flow-logs/${var.environment}-shared"
  role_name            = "${var.environment}-shared-net-flow-logs"
  permissions_boundary = local.permissions_boundary
  tags                 = local.tags
}
