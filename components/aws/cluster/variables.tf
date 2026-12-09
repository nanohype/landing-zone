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

  # The EKS module names the system node group's IAM role with the prefix
  # <env>-system-eks-node-group-, which IAM caps at 38 characters, leaving 26
  # for the suffix it appends within the role name's 64.
  validation {
    condition     = length("${var.environment}-system-eks-node-group-") <= 38
    error_message = "environment is too long: the system node group's IAM role prefix '<env>-system-eks-node-group-' must fit IAM's 38-char name_prefix limit, so environment has at most 15 chars."
  }
}

variable "region" {
  description = "AWS region. Scopes the OTel collector's log-group grant, and counts in cluster_name's bound on the account- and region-qualified bucket names other components build from the cluster's name."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster base name (prefixed with environment)"
  type        = string
  default     = "platform"

  # The EKS module names the cluster's IAM role with the prefix
  # <environment>-<cluster_name>-cluster-, which IAM caps at 38 characters. For
  # every real region the bucket bound below is the tighter of the two; this one
  # holds the prefix by itself, because region carries no length bound.
  validation {
    condition     = length("${var.environment}-${var.cluster_name}-cluster-") <= 38
    error_message = "cluster_name is too long: the EKS cluster IAM role prefix '<environment>-<cluster_name>-cluster-' must fit IAM's 38-char name_prefix limit. With environment='${var.environment}', cluster_name has at most ${28 - length(var.environment)} chars."
  }

  # The cluster's name, <environment>-<cluster_name>, is an input to every
  # component that builds a name from it: envcommon wires
  # dependency.cluster.outputs.cluster_name into ten. The tightest is agent-iam's
  # model-artifacts bucket, <cluster>-<account:12>-<region>-model-artifacts,
  # held to S3's 63. agent-iam refuses a longer cluster name at its own plan,
  # but by then this cluster exists, so the cluster refuses it first, here.
  # scripts/check-name-lengths.py proves that each consumer's bound holds for
  # every name these validations accept.
  validation {
    condition     = length("${var.environment}-${var.cluster_name}-000000000000-${var.region}-model-artifacts") <= 63
    error_message = "cluster_name is too long for the names built from the cluster's: agent-iam's bucket '<environment>-<cluster_name>-<account:12>-<region>-model-artifacts' must fit S3's 63-char limit. With environment='${var.environment}' and region='${var.region}', cluster_name has at most ${32 - length(var.environment) - length(var.region)} chars."
  }

  # no-doubled-env: reject a base name that repeats the environment token. This
  # component composes local.cluster_name = "<environment>-<cluster_name>", so a
  # value equal to or prefixed with "<environment>-" (cluster_name =
  # "development-platform") produces a doubled "development-development-platform"
  # and carries the doubling into every cluster-scoped IAM/KMS/S3 name derived
  # from it. The guard belongs at the variable boundary because the composition is
  # a plain string join with nothing downstream that can reject the result.
  #
  # fleet/aws/cluster-stack carries the same guard on the same variable, and the
  # four multi-tenant components carry it on their tenant keys. This is the one
  # composition site that did not, which is why a name-shaped defect could enter
  # through the component every workload cluster is built from.
  validation {
    condition     = var.cluster_name != var.environment && !startswith(var.cluster_name, "${var.environment}-")
    error_message = "cluster_name must not equal or be prefixed with the environment token '${var.environment}-': it composes into a doubled '<env>-<env>-...' cluster name."
  }

}

variable "cluster_version" {
  description = "Kubernetes version"
  type        = string
  # renovate: datasource=github-releases depName=kubernetes/kubernetes
  default = "1.36" # k8s-version

  # EKS takes the control-plane version as major.minor only ("1.36", not "1.36.2"
  # or "v1.36"). Reject the common malformed shapes at plan time rather than
  # letting the module surface a late, opaque API error.
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.cluster_version))
    error_message = "cluster_version must be Kubernetes major.minor, e.g. \"1.36\" (no patch component, no leading \"v\")."
  }
}

variable "eks_addon_versions" {
  description = <<-EOT
    Pinned EKS managed add-on versions, keyed by addon name (vpc-cni, coredns,
    kube-proxy, aws-ebs-csi-driver, snapshot-controller, eks-pod-identity-agent,
    amazon-cloudwatch-observability). Pinning makes the
    addon set reproducible instead of rolling to most_recent on every apply. The
    defaults are the EKS-default versions for the default cluster_version (1.36);
    RE-PIN THEM WHEN cluster_version CHANGES. Source current values with
    ``aws eks describe-addon-versions --kubernetes-version <ver> --query 'addons[].{n:addonName,v:addonVersions[?compatibilities[?clusterVersion==`"<ver>"` && defaultVersion]].addonVersion|[0]}'``.
    A map set here replaces the default whole: an addon it omits falls back to
    most_recent for that addon only.
  EOT
  type        = map(string)
  # EKS addon builds have no Renovate datasource. The authoritative source is
  # `aws eks describe-addon-versions --kubernetes-version <ver>` — an AWS API
  # rather than a registry — and the -eksbuild.N suffix corresponds to no upstream
  # release. Each pin below therefore carries its own waiver rather than one
  # waiver covering the block: a block-level waiver would silently adopt every
  # addon added after it, which is the shape that lets an unwatched pin in.
  #
  # The one relationship that CAN be checked is asserted instead of described:
  # scripts/check-version-coverage.py requires kube-proxy's minor to equal
  # cluster_version, since those going out of step is what this map prevents.
  default = {
    vpc-cni                = "v1.22.3-eksbuild.1"  # renovate-ok: no Renovate datasource for EKS addon builds
    coredns                = "v1.14.3-eksbuild.3"  # renovate-ok: no Renovate datasource for EKS addon builds
    kube-proxy             = "v1.36.0-eksbuild.13" # renovate-ok: no Renovate datasource for EKS addon builds
    aws-ebs-csi-driver     = "v1.63.1-eksbuild.1"  # renovate-ok: no Renovate datasource for EKS addon builds
    eks-pod-identity-agent = "v1.3.10-eksbuild.3"  # renovate-ok: no Renovate datasource for EKS addon builds
    # The pin also selects the Container Insights PIPELINE, not just a build.
    # From v6.2.0 the addon can run either the Classic (CloudWatch-format, EMF)
    # or the OTel (Prometheus-native names) pipeline, and they publish different
    # metric names. The observability component's alarms read CloudWatch-format
    # names, so this cluster runs Classic — which is what the addon's defaults
    # select at this version. Re-check that when bumping.
    amazon-cloudwatch-observability = "v6.4.0-eksbuild.1" # renovate-ok: no Renovate datasource for EKS addon builds
  }
}

# Network inputs (from network component)
variable "vpc_id" {
  description = "VPC ID"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs for EKS nodes"
  type        = list(string)
}

variable "public_subnet_ids" {
  description = "Public subnet IDs for load balancers"
  type        = list(string)
}

variable "stamp_subnet_tags" {
  description = <<-EOT
    Stamp this cluster's `kubernetes.io/cluster/<cluster>=shared` ownership tag onto the
    shared subnets (aws_ec2_tag). true (default) when the cluster owns or shares an
    in-account VPC. Set false when the cluster adopts a VPC it does not own (a
    cross-account VPC shared over RAM): a participant cannot tag a foreign-owned
    subnet, so the network owner (shared-network) owns subnet tagging in that topology.
  EOT
  type        = bool
  default     = true
}

# Cluster access
variable "cluster_endpoint_public_access" {
  description = "Enable public API endpoint — explicit opt-in; private by default (requires VPC endpoints for eks and eks-auth when false)"
  type        = bool
  default     = false
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the public EKS API endpoint. Required (non-empty) whenever cluster_endpoint_public_access is true — there is no 0.0.0.0/0 fallback. Set to your operator IP(s)."
  type        = list(string)
  default     = []

  # Secure-by-default: a public API endpoint with no allow-list is world-reachable. Reject
  # that combination at plan time rather than silently opening it to 0.0.0.0/0. (Empty is fine
  # when public access is off — the CIDRs are then unused.)
  validation {
    condition     = !var.cluster_endpoint_public_access || length(var.cluster_endpoint_public_access_cidrs) > 0
    error_message = "cluster_endpoint_public_access_cidrs must be a non-empty allow-list when cluster_endpoint_public_access is true (no 0.0.0.0/0 default)."
  }
}

variable "access_entries" {
  description = <<-EOT
    Extra EKS access entries for IAM principals, keyed by name. The principal
    that applies this component is already granted cluster-admin via
    enable_cluster_creator_admin_permissions, so this defaults to empty;
    populate it per-environment with real principal ARNs (CI roles, SSO admin
    roles, etc.). Do NOT put placeholder ARNs here — an invalid principal_arn
    fails the apply.
  EOT
  type        = any
  default     = {}
}

# System node group
variable "system_node_instance_types" {
  description = "Instance types for system node group (Graviton/arm64 — pair with the ARM_64 AMI)"
  type        = list(string)
  default     = ["m7g.xlarge", "m6g.xlarge"]
}

variable "system_node_min_size" {
  description = "Minimum number of system nodes"
  type        = number
  default     = 2
}

variable "system_node_max_size" {
  description = "Maximum number of system nodes"
  type        = number
  default     = 6
}

variable "system_node_desired_size" {
  description = "Desired number of system nodes"
  type        = number
  default     = 2
}

variable "system_node_disk_size" {
  description = <<-EOT
    Size in GB of the Bottlerocket DATA volume (/dev/xvdb) on system nodes — where
    container images and ephemeral storage live. NOT the OS volume (/dev/xvda), which
    is read-only and stays at the AMI's 2 GiB.

    The default must comfortably hold the whole addon catalog's image set. The AMI's
    own default is 20 GiB, which does not: a fresh install pulled itself into
    DiskPressure and the kubelet evicted 30 pods mid-convergence.
  EOT
  type        = number
  default     = 100

  validation {
    # 20 GiB is the AMI default that caused the eviction storm; anything at or below it
    # reproduces the bug this variable exists to prevent.
    condition     = var.system_node_disk_size >= 50
    error_message = "system_node_disk_size must be at least 50 GB — the platform's addon image set does not fit in less, and the nodes hit DiskPressure while still converging."
  }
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

# --- cross-account vending (eks-fleet rung 2) -------------------------------
# When this cluster is vended into a workload account, the management hub assumes
# that account's fleet-vend role to provision it. fleet-vend double-locks
# iam:CreateRole (and CreatePolicy): every IAM role + the encryption policy this
# component mints must land under the /eks-fleet/ path AND every role must carry
# the vend boundary (iam:PermissionsBoundary condition). Defaults "/" + empty =
# unchanged behavior outside the fleet gate.
variable "cluster_iam_role_path" {
  description = "IAM path for every IAM role + managed policy the cluster mints (cluster role, system node-group role, Karpenter controller/node roles, IRSA roles, encryption policy). Set to \"/eks-fleet/\" for cross-account fleet-vend gating; \"/\" (default) = root path = unchanged same-account behavior."
  type        = string
  default     = "/"
}

variable "cluster_permissions_boundary_arn" {
  description = "Permissions-boundary ARN attached to every IAM role the cluster mints. Fleet vends MUST set it to the vend/hub boundary ARN — the fleet roles' CreateRole gate rejects any role that doesn't carry their ceiling. Empty (default) = no boundary (running outside the fleet gate)."
  type        = string
  default     = ""
}
