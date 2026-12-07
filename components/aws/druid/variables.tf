variable "environment" {
  description = "Environment name (development, staging, production)"
  type        = string

  # Format contract, not a closed enum: the platform legitimately uses development, staging,
  # production, prod, hub, org, management, and per-workload derivations, so pinning a
  # fixed set would reject valid environments. This still catches empty/uppercase/typo'd
  # values before they flow into resource names, tags, and SSM paths.
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase, start with a letter, and contain only letters, digits, and hyphens."
  }
}

variable "region" {
  description = "AWS region"
  type        = string
}

variable "network" {
  description = <<-EOT
    VPC placement facts from the network component's `network` output, taken as one object
    rather than as loose vpc_id / subnet scalars that could disagree. The network producer
    guarantees the private subnets reside in vpc_id (built there in create mode, asserted
    there in adopt mode), so consuming the object whole is what makes the triple correct by
    construction. ownership_mode is create when this account owns the VPC and adopt when it
    participates in a VPC owned by another account (a RAM-shared VPC); in adopt mode druid
    mints its own Aurora/MSK security groups in the shared VPC — the AWS-supported participant
    pattern — and network-preflight.tf asserts placement at plan.
  EOT
  type = object({
    vpc_id             = string
    ownership_mode     = string
    private_subnet_ids = list(string)
    private_subnet_azs = list(string)
  })

  validation {
    condition     = contains(["create", "adopt"], var.network.ownership_mode)
    error_message = "network.ownership_mode must be \"create\" or \"adopt\"."
  }

  validation {
    condition     = length(var.network.private_subnet_ids) > 0
    error_message = "network.private_subnet_ids must be non-empty — Aurora and MSK are placed in these subnets."
  }
}

variable "node_sg_id" {
  description = "EKS node security group ID — the source of every packet a pod sends out of the cluster, and therefore the only thing a datastore's ingress rule can usefully allow."
  type        = string
}

# tflint-ignore: terraform_unused_declarations
variable "cluster_sg_id" {
  description = "EKS cluster security group ID. Declared for envcommon interface uniformity and deliberately not read: it is attached to the CONTROL PLANE's ENIs, so no packet a pod sends carries it, and a datastore admitting it accepts connections from nobody. The group that matters is node_sg_id."
  type        = string
}

variable "cluster_name" {
  description = "Name of the EKS cluster the Pod Identity association targets."
  type        = string
}

variable "tenants" {
  description = "Map of Druid tenant configurations"
  type = map(object({
    rds_min_acu         = optional(number, 0.5)
    rds_max_acu         = optional(number, 8)
    rds_backup_days     = optional(number, 7)
    rds_readers         = optional(number, 0)
    msk_enabled         = optional(bool, true)
    deletion_protection = optional(bool, true)
    index_logs_expiry   = optional(number, 30)
    msq_expiry          = optional(number, 1)
  }))

  # Aurora replicas beside the metadata store's first instance. Aurora takes up to 15.
  validation {
    condition     = alltrue([for t in values(var.tenants) : t.rds_readers >= 0 && t.rds_readers <= 15 && floor(t.rds_readers) == t.rds_readers])
    error_message = "rds_readers must be a whole number from 0 to 15: Aurora takes up to 15 replicas."
  }

  # no-doubled-env: reject a tenant key that repeats the environment token, which
  # would compose into a doubled "<env>-druid-<env>-…" name.
  validation {
    condition     = alltrue([for k in keys(var.tenants) : k != var.environment && !startswith(k, "${var.environment}-")])
    error_message = "a tenant key must not equal or be prefixed with the environment token '${var.environment}-': it composes into a doubled '<env>-druid-<env>…' resource name."
  }

  # bucket-global-uniqueness budget: the tightest S3 name is
  # <env>-druid-<tenant>-<account:12>-deepstorage; S3 caps names at 63 chars.
  validation {
    condition     = alltrue([for k in keys(var.tenants) : length("${var.environment}-druid-${k}-000000000000-deepstorage") <= 63])
    error_message = "a tenant key is too long: '<env>-druid-<tenant>-<account:12>-deepstorage' must fit S3's 63-char limit. With environment='${var.environment}' and a 12-char account id, a tenant key has at most ${63 - length(var.environment) - 32} chars."
  }
}

variable "force_destroy_buckets" {
  description = <<-EOT
    Permit a full teardown of this component in any environment: empty its S3 buckets, skip
    Aurora's final snapshot, and clear Aurora's deletion protection. Development already
    permits all three unconditionally; this is the opt-in for everywhere else.

    One lever, every gate. A teardown gate that stays armed while its siblings open does not
    protect the data — it destroys the buckets and then wedges on the database, which is
    strictly worse than either posture on its own.

    It exists because a cluster here is an agent-managed, often short-lived thing — eks-fleet
    vends spokes with a ttlDays and a hub reaper that deletes them on expiry — so a teardown is
    an ordinary lifecycle event rather than an emergency. Without this, a reverse teardown of a
    non-development spoke wedges on BucketNotEmpty / missing final_snapshot_identifier and
    leaves the cluster, VPC and NAT gateways standing and billing.

    Deliberately two acts, not one flag: none of the three take effect until a successful apply
    lands them in state, so an operator (or an agent) must apply with this set and only then
    destroy. There is no single command that reaches a populated production deepstorage bucket
    or drops a production Aurora.

    What it exposes: deepstorage holds the tenant's Druid segments — the sole durable copy of
    that tenant's historical data on this cluster — and the tenant's Aurora cluster, whose
    protection the permitting apply clears. Leave it false unless the cluster is genuinely
    disposable.
  EOT
  type        = bool
  default     = false
}

variable "team" {
  description = "Owning team for this component"
  type        = string
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}

variable "backup_policy" {
  description = <<-EOT
    Value of the BackupPolicy tag stamped on this component's data stores, matching
    an aws_backup_selection key in the backup component so the central plan's tag
    selector picks them up.

    Empty (the default) stamps nothing and the stores are backed up by nothing.
    That is opt-in rather than fail-safe on purpose: enrolling a resource in a plan
    is a billed act, and a component that silently enrolled every store it created
    would put backup cost in an account whose operator never asked for it. What the
    default must not do is hide the choice — the tag's absence is visible in the
    plan, and scripts/check-backup-coverage.py fails on any data store where the
    tag can neither be set nor is exempt with a reason.
  EOT
  type        = string
  default     = ""

  # A value that matches no plan key selects nothing, so it reads as protected
  # while being ignored. This root cannot see the backup component's keys, so it
  # asserts the shape only.
  validation {
    condition     = var.backup_policy == "" || can(regex("^[a-z][a-z0-9-]*$", var.backup_policy))
    error_message = "backup_policy must be empty, or a lowercase plan key (letters, digits, hyphens) matching a key in the backup component's backup_plans."
  }
}

variable "permissions_boundary_arn" {
  description = "Permissions-boundary ARN attached to every IAM role this component creates: each tenant's workload identities (historical, ingestion and query, and msk-client when MSK is on). Empty (default) = no boundary."
  type        = string
  default     = ""

  # IAM refuses a boundary that is not a policy ARN only when the role is
  # created, after a plan that showed nothing wrong.
  validation {
    condition     = var.permissions_boundary_arn == "" || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/.+$", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be empty or an IAM policy ARN: arn:<partition>:iam::<account-id>:policy/<path><name>."
  }
}
