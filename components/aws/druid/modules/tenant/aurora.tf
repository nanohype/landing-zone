################################################################################
# Aurora PostgreSQL Serverless v2
################################################################################

locals {
  db_name     = "druid_${replace(var.tenant_id, "-", "_")}"
  db_username = "druid_admin"
  prefix      = "${var.environment}-druid-${var.tenant_id}"
  # Account-qualified so S3 bucket names are globally unique (S3's namespace is
  # global). The component's `tenants` variable validation asserts the composed
  # length fits 63.
  bucket_prefix = "${local.prefix}-${var.account_id}"
  tenant_tags   = merge(var.tags, { Tenant = var.tenant_id })

  # The BackupPolicy tag is a claim about protection, so it goes only on the
  # resources the central plan can actually protect, and only when an operator has
  # named a plan. Tenant-scoped IAM roles, KMS keys, security groups and log groups
  # keep the plain tag set: AWS Backup has no resource type for them, and a tag
  # that selects nothing reads as covered while covering nothing.
  data_tags = var.backup_policy == "" ? local.tenant_tags : merge(local.tenant_tags, { BackupPolicy = var.backup_policy })


  # Teardown posture: development always allows a full destroy; elsewhere it is
  # opt-in via force_destroy_buckets (same two-act contract as agent-iam). Without
  # skip_final_snapshot=true OR a final_snapshot_identifier, the provider refuses
  # the destroy with "final_snapshot_identifier is required when skip_final_snapshot
  # is false" — which is the wedge that stranded every environment before this local.
  allow_teardown = var.environment == "development" || var.force_destroy_buckets
}

resource "aws_db_subnet_group" "this" {
  name       = "${local.prefix}-aurora"
  subnet_ids = var.private_subnets

  tags = merge(local.tenant_tags, {
    Name = "${local.prefix}-aurora"
  })
}

# Where the metadata store's Aurora instances sit. The cluster identifier is the
# one rds-aurora takes as `name` below.
module "aurora_instances" {
  source = "../../../../../modules/aws/aurora-instances"

  cluster_identifier = "${local.prefix}-aurora"
  availability_zones = var.availability_zones
  readers            = var.tenant_config.rds_readers
}

# What each of the metadata store's Aurora instances is created with: the zone
# aurora_instances places it in, and promotion tier 0 (see `instances` below).
locals {
  aurora_instance_settings = {
    for key, zone in module.aurora_instances.availability_zones :
    key => { availability_zone = zone, promotion_tier = 0 }
  }
}

module "aurora" {
  source  = "terraform-aws-modules/rds-aurora/aws"
  version = "~> 10.0"

  name        = "${local.prefix}-aurora"
  engine      = "aurora-postgresql"
  engine_mode = "provisioned"
  # Major-only by design. RDS resolves it to the newest minor the region offers,
  # so a retired patch cannot strand the component. A full pin bets on what AWS
  # still offers in every region an adopter deploys into, and that differs by
  # region — pinned at "16.6" this failed every apply with `Cannot find version
  # 16.6 for aurora-postgresql` once AWS withdrew it, after the VPC and the EKS
  # cluster were already built and billing. Enforced by
  # scripts/check-engine-version-pins.py.
  engine_version = "16"

  database_name   = local.db_name
  master_username = local.db_username

  manage_master_user_password = true

  vpc_id               = var.vpc_id
  db_subnet_group_name = aws_db_subnet_group.this.name
  security_group_ingress_rules = {
    eks_ingress = {
      from_port                    = 5432
      to_port                      = 5432
      ip_protocol                  = "tcp"
      referenced_security_group_id = var.node_sg_id
      description                  = "PostgreSQL from the EKS node ENIs"
    }
  }

  storage_encrypted = true
  apply_immediately = var.environment != "production"

  serverlessv2_scaling_configuration = {
    min_capacity = var.tenant_config.rds_min_acu
    max_capacity = var.tenant_config.rds_max_acu
  }

  cluster_instance_class = "db.serverless"
  # The first instance, then one reader per replica asked for, each new one in the
  # zone the cluster's instances then occupy least, so no two share a zone while
  # there are zones to spare. A reader in another zone survives the loss of the
  # writer's host or zone, and a failover promotes it in about half a minute
  # instead of waiting for Aurora to replace the instance. The keys name instances, not roles: a new
  # cluster's instances are created together and any of them can come up as the
  # writer, and a failover makes a reader the writer.
  #
  # Every instance is put in promotion tier 0 rather than left to a default. A
  # Serverless v2 reader in tier 0 or 1 scales with the writer, so the reader a
  # failover promotes already runs at the writer's capacity; one in tier 2 or
  # above scales with its own load alone, and takes the writes undersized.
  instances = {
    for key, instance in local.aurora_instance_settings :
    key => { availability_zone = instance.availability_zone, promotion_tier = instance.promotion_tier }
  }

  backup_retention_period = var.tenant_config.rds_backup_days

  # Every teardown gate moves on one lever. A permitted teardown clears protection
  # here in the same apply that lands force_destroy on the buckets, so the destroy
  # that follows reaches both; otherwise the leaf's own pin stands.
  #
  # Splitting the two is worse than either posture on its own: the bucket modules
  # hold no reference to this cluster, so the graph walker destroys them
  # concurrently. Protection left armed while the snapshot is skipped means the
  # buckets empty, DeleteDBCluster fails, and the reverse sweep halts above
  # cluster and network — deepstorage gone, the database still standing, and EKS,
  # VPC and NAT still billing.
  deletion_protection = local.allow_teardown ? false : var.tenant_config.deletion_protection

  # Always set one of these so the destroy is reachable. Development /
  # force_destroy_buckets skip the snapshot; otherwise take a final snapshot under
  # a stable identifier so a careful teardown still works.
  skip_final_snapshot       = local.allow_teardown
  final_snapshot_identifier = local.allow_teardown ? null : "${local.prefix}-aurora-final"

  tags = local.data_tags
}
