variable "environment" {
  description = "Environment name — the leading token of every datastore's resource name."
  type        = string
}

variable "account_id" {
  description = "AWS account ID — embedded into S3 bucket names for global uniqueness."
  type        = string
}

variable "tenant_id" {
  description = "The Platform name (Platform.metadata.name) — the middle token of every datastore's resource name. Not the owning team, which arrives as the Team tag: the operator scopes its datastore-access ARNs to <env>-<platform>-<datastore>, so any other value here grants the tenant nothing it can reach. The component-level tenants validation proves the composed names fit each service's limit. The PlatformId tag is NOT this value alone — it is cluster-qualified, see locals.tf."
  type        = string
}

variable "cluster_name" {
  description = "Full EKS cluster name (<environment>-<clusterBase>) whose operator owns these tenants. Qualifies the PlatformId cost-attribution tag so co-located sibling clusters hosting a Platform of the same name do not share one CUR attribution row, and names this Platform's operator identities (<cluster>-<platform>-tenant and <cluster>-<platform>-session) in the tenant key's policy. Must match the cluster_name the operator runs with."
  type        = string

  validation {
    condition     = length(var.cluster_name) > 0
    error_message = "cluster_name is required: it qualifies the PlatformId tag, and an empty value renders '-<tenant>', which silently attributes every co-located cluster's spend to one row."
  }
}

variable "datastores" {
  description = "The tenant's declared datastores, mirroring the Platform CR's spec.datastores. Each entry names a datastore and its kind, carrying at most the one config block matching that kind (stream carries none); an omitted block takes the young/light defaults."
  type = list(object({
    name            = string
    kind            = string
    deletion_policy = optional(string, "Retain")
    relational = optional(object({
      # Major-only: RDS resolves the newest minor the region offers, so a patch
      # AWS retires cannot strand the apply. See the parent variable.
      engine_version        = optional(string, "16")
      min_acu               = optional(number, 0.5)
      max_acu               = optional(number, 8)
      backup_retention_days = optional(number, 7)
      deletion_protection   = optional(bool, true)
      # Replicas beside the first instance; unset takes relational_readers.
      readers = optional(number)
    }), {})
    key_value = optional(object({
      partition_key          = object({ name = string, type = string })
      sort_key               = optional(object({ name = string, type = string }))
      billing_mode           = optional(string, "PAY_PER_REQUEST")
      ttl_attribute          = optional(string)
      point_in_time_recovery = optional(bool, true)
      global_secondary_indexes = optional(list(object({
        name          = string
        partition_key = object({ name = string, type = string })
        sort_key      = optional(object({ name = string, type = string }))
        projection    = optional(string, "ALL")
      })), [])
    }))
    object_store = optional(object({
      versioning            = optional(bool, true)
      lifecycle_expire_days = optional(number, 0)
    }), {})
    queue = optional(object({
      fifo                       = optional(bool, false)
      visibility_timeout_seconds = optional(number, 30)
      message_retention_seconds  = optional(number, 345600)
      max_receive_count          = optional(number, 0)
    }), {})
    cache = optional(object({
      engine    = optional(string, "valkey")
      node_type = optional(string, "cache.t4g.micro")
      replicas  = optional(number, 0)
    }), {})
  }))
}

variable "vpc_id" {
  description = "VPC the datastore security groups attach to."
  type        = string
}

variable "private_subnets" {
  description = "Private subnet IDs for the Aurora, ElastiCache, and MSK subnet groups."
  type        = list(string)
}

variable "availability_zones" {
  description = "The private subnets' distinct zones, sorted: the zones a relational datastore's Aurora instances are spread across."
  type        = list(string)
}

variable "relational_readers" {
  description = "Readers a relational datastore runs where it sets none of its own."
  type        = number
}

variable "node_sg_id" {
  description = "EKS node security group ID — the source of every packet a pod sends out of the cluster, and therefore the only thing a datastore's ingress rule can usefully allow."
  type        = string
}

variable "backup_policy" {
  description = "Value of the BackupPolicy tag stamped on every datastore, so the central backup plan's tag selector picks it up."
  type        = string
}

variable "force_destroy_buckets" {
  description = "Opt-in, outside development, to empty object-store buckets on destroy and skip Aurora's final snapshot. Development always allows both."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "ses" {
  description = "Whether the tenant sends mail: its Platform declares the ses capability (spec.identity.capabilities) and the environment does not hold sending off. When it does, this module verifies <tenant_id>.<ses_parent_domain> as an SES identity with Easy DKIM, writes its DKIM records into ses_hosted_zone_id, and publishes the domain at /eks-agent-platform/<cluster_name>/<tenant_id>/ses/domain, where the operator reads it."
  type        = bool
  default     = false
}

variable "ses_hosted_zone_id" {
  description = "The environment's public hosted zone, the one the dns component owns, which holds the DKIM records of the tenant's sending domain. Read only when ses is set."
  type        = string
  default     = null
}

variable "ses_parent_domain" {
  description = "The environment's domain, as the dns component publishes it. The tenant sends from <tenant_id>.<ses_parent_domain>. Read only when ses is set."
  type        = string
  default     = null
}
