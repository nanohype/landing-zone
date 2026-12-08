################################################################################
# relational -> Aurora PostgreSQL Serverless v2
################################################################################

resource "aws_db_subnet_group" "relational" {
  for_each = local.relational_stores

  name       = "${local.prefix}-${each.key}"
  subnet_ids = var.private_subnets

  tags = merge(local.tenant_tags, { Name = "${local.prefix}-${each.key}" })
}

# Where each relational datastore's Aurora instances sit. A datastore's readers
# are its own `readers`, or the environment's relational_readers where it sets
# none. The cluster identifier is the one rds-aurora takes as `name` below.
module "relational_instances" {
  source   = "../../../../../modules/aws/aurora-instances"
  for_each = local.relational_stores

  cluster_identifier = "${local.prefix}-${each.key}"
  availability_zones = var.availability_zones
  readers            = coalesce(each.value.relational.readers, var.relational_readers)
}

# What each relational datastore's Aurora instances are created with: the zone
# relational_instances places each in, and promotion tier 0 (see `instances`
# below).
locals {
  relational_instance_settings = {
    for name, placement in module.relational_instances : name => {
      for key, zone in placement.availability_zones :
      key => { availability_zone = zone, promotion_tier = 0 }
    }
  }
}

module "relational" {
  source   = "terraform-aws-modules/rds-aurora/aws"
  version  = "~> 10.0"
  for_each = local.relational_stores

  name           = "${local.prefix}-${each.key}"
  engine         = "aurora-postgresql"
  engine_mode    = "provisioned"
  engine_version = each.value.relational.engine_version

  database_name   = "app_${replace(each.key, "-", "_")}"
  master_username = "app_admin"

  # RDS manages the master credential in Secrets Manager, under a name it derives
  # from the cluster's own AWS-generated resource id — so the ARN is knowable only
  # after apply, never by convention. The parent component publishes it to SSM,
  # which is what lets the operator scope this tenant's Secrets Manager grant to
  # this one secret rather than to the rds!cluster-* prefix every Aurora cluster
  # in the account shares.
  manage_master_user_password = true
  # Encrypted with the tenant's own key rather than the AWS-managed default, so a
  # cross-tenant GetSecretValue fails at decrypt even if an IAM statement is ever
  # over-broad again. AWS does not permit changing this key once RDS is managing
  # the secret, so it has to be right at create.
  master_user_secret_kms_key_id = aws_kms_key.tenant.arn

  vpc_id               = var.vpc_id
  db_subnet_group_name = aws_db_subnet_group.relational[each.key].name
  security_group_ingress_rules = {
    eks_ingress = {
      from_port                    = 5432
      to_port                      = 5432
      ip_protocol                  = "tcp"
      referenced_security_group_id = var.node_sg_id
      description                  = "PostgreSQL from the EKS nodes. Pods egress via the node ENI, so the cluster SG (control-plane ENIs) would admit nothing"
    }
  }

  storage_encrypted = true
  apply_immediately = var.environment != "production"

  serverlessv2_scaling_configuration = {
    min_capacity = each.value.relational.min_acu
    max_capacity = each.value.relational.max_acu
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
    for key, instance in local.relational_instance_settings[each.key] :
    key => { availability_zone = instance.availability_zone, promotion_tier = instance.promotion_tier }
  }

  backup_retention_period = each.value.relational.backup_retention_days

  # Every teardown gate moves on one lever — see objectstore.tf, which gates
  # force_destroy on the same local. A permitted teardown clears protection here in
  # the same apply, so the destroy that follows reaches the database as well as the
  # buckets; otherwise the datastore's own declaration stands.
  deletion_protection = local.allow_teardown ? false : each.value.relational.deletion_protection

  # Always set one of these so the destroy is reachable, and let the datastore's
  # own declaration reach the snapshot rather than only the operator's lever.
  #
  # deletionPolicy lands on this axis, not on deletion_protection above. Joining
  # it to protection would read `local.retain[each.key] || deletion_protection`,
  # and since Retain is the default that short-circuits true — a tenant setting
  # relational.deletionProtection = false would see it accepted and not in force.
  # On this axis the two are independent and both must open: `deletionPolicy: Delete`
  # alone still does not drop a protected database, which is the two-act contract
  # restated at the datastore level.
  #
  # The identifier carries a random suffix because a manual cluster snapshot
  # outlives its cluster and is removed only explicitly. A stable name meant the
  # second create/destroy cycle of the same environment+tenant+datastore failed
  # DeleteDBCluster with DBClusterSnapshotAlreadyExistsFault, wedging the destroy
  # above the cluster — and eks-fleet vends TTL'd spokes, so repeat cycles under
  # one name are the ordinary case rather than an edge.
  skip_final_snapshot       = local.allow_teardown || !local.retain[each.key]
  final_snapshot_identifier = local.allow_teardown || !local.retain[each.key] ? null : "${local.prefix}-${each.key}-final-${random_id.relational_final[each.key].hex}"

  tags = local.datastore_tags["relational"]
}

# The final snapshot's disambiguator. Destroy-time only, so changing it never
# touches a running cluster; it exists so the identifier is unique per created
# cluster rather than per name, which is what makes a second create/destroy cycle
# of the same datastore reach its destroy instead of colliding with the snapshot
# the first one left behind.
resource "random_id" "relational_final" {
  for_each = local.relational_stores

  byte_length = 4
}
