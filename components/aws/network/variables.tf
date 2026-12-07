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

  # The flow-log delivery role is <env>-vpc-flow-logs, which IAM caps at 64.
  validation {
    condition     = length("${var.environment}-vpc-flow-logs") <= 64
    error_message = "environment is too long: the flow-log role '<env>-vpc-flow-logs' must fit IAM's 64-char role-name limit, so environment has at most 50 chars."
  }
}

variable "region" {
  description = "AWS region the component deploys into; scopes the availability-zone lookup."
  type        = string
}

variable "network_mode" {
  description = <<-EOT
    create — this component owns a VPC: it builds the VPC, subnets, endpoints, egress,
    and the ELB role tags (the default).

    adopt — this component participates in a VPC it does not own (a shared VPC in the
    same account, or one shared cross-account via AWS RAM). It builds nothing: it
    resolves vpc_id / subnets / CIDR / AZs from the adopt_* inputs and re-exports them
    through the same outputs, so a consuming cluster wires against one interface either
    way. The owner (a shared-network account) runs the VPC, the endpoints, and the
    subnet tagging.
  EOT
  type        = string
  default     = "create"

  validation {
    condition     = can(regex("^(create|adopt)$", var.network_mode))
    error_message = "network_mode must be exactly \"create\" or \"adopt\"."
  }

  # The cross-mode contract (a field from the wrong side is a contradiction, not a no-op)
  # is enforced on each field's own variable below, referencing network_mode one way — the
  # levers reject adopt mode, the adopt_* inputs reject create mode. Anchoring both halves
  # here instead would make network_mode and the adopt_* variables reference each other and
  # form a validation cycle.
  #
  # The contract has one stated exception, because a guard that cannot exist is worse stated
  # than admitted. enable_s3_gateway_endpoint, enable_interface_endpoints and
  # enable_eks_interface_endpoint default to TRUE — the create-mode "on" value — so an
  # adopt-rejecting validation on them would reject every adopt leaf's defaults, and there is
  # no unset state to distinguish "left alone" from "deliberately on". They are inert under
  # adopt (their resources are gated on create mode; the owner runs endpoints), and they are
  # the only inputs here for which "inert" rather than "rejected" is the honest description.
  #
  # max_azs is not in that exception list because it is not create-only: adopt mode uses it to
  # assert the adopted private subnets span at least that many zones (adopt.tf). It is a
  # both-modes input and must never be given an adopt-rejecting guard.
}

# --- create-mode inputs -----------------------------------------------------
variable "vpc_cidr" {
  description = "CIDR block for the VPC (create mode, literal allocation). Mutually exclusive with ipam_pool_id."
  type        = string
  default     = "10.0.0.0/16"

  # adopt mode participates in a VPC it does not own, so its CIDR is the owner's — this input
  # has nothing to act on. Compared against the default rather than "" because this variable
  # has a meaningful default: there is no unset state to test, so the default IS the sentinel
  # (the same shape ipam_pool_id's mutual-exclusion check uses below).
  validation {
    condition     = var.network_mode != "adopt" || var.vpc_cidr == "10.0.0.0/16"
    error_message = "vpc_cidr is a create-mode lever and does not apply when network_mode = adopt — an adopted VPC's CIDR is resolved from the owner. Leave it at its default."
  }
}

variable "ipam_pool_id" {
  description = <<-EOT
    IPAM pool the VPC CIDR is drawn from (create mode). Empty (default) = literal
    allocation from vpc_cidr. When set, the VPC CIDR is allocated from this pool at
    ipam_netmask_length and subnet blocks are carved from the pool's previewed CIDR.
    Cross-account, this is the org IPAM env sub-pool shared in over RAM.
  EOT
  type        = string
  default     = ""

  # A VPC CIDR comes from exactly one source. Setting an IPAM pool AND overriding the
  # literal vpc_cidr is contradictory — reject it rather than silently ignoring one.
  validation {
    condition     = var.ipam_pool_id == "" || var.vpc_cidr == "10.0.0.0/16"
    error_message = "ipam_pool_id and a non-default vpc_cidr are mutually exclusive — with an IPAM pool the CIDR is drawn from the pool, so leave vpc_cidr at its default."
  }

  # adopt mode participates in a VPC it does not own, so this create-mode lever has nothing
  # to act on — reject the combination rather than silently ignoring it.
  validation {
    condition     = var.network_mode != "adopt" || var.ipam_pool_id == ""
    error_message = "ipam_pool_id is a create-mode lever and does not apply when network_mode = adopt — leave it unset for an adopted VPC."
  }
}

variable "ipam_netmask_length" {
  description = "Netmask length of the VPC CIDR to allocate from ipam_pool_id: 16 to 20 when ipam_pool_id is set (16 for a /16), and 0, the default, for a literal allocation. Subnets are carved 8 bits smaller than the VPC block, so a /20 yields /28 subnets, the smallest AWS allows."
  type        = number
  default     = 0

  # An IPAM allocation needs a netmask; a literal allocation must not carry one. The upper
  # bound is 20, not the /28 the pool itself allows: subnets are carved 8 bits smaller than
  # the VPC block (cidrsubnet(..., 8, ...) in main.tf), so a /20 base is the smallest that
  # still yields /28 subnets — AWS's minimum subnet size — across the public and private
  # tiers. A longer base (a /21 or beyond) carves sub-/28 subnets AWS rejects at apply, and
  # anything past /24 fails even earlier with a raw cidrsubnet "insufficient address space"
  # provider error instead of this message.
  validation {
    condition     = var.ipam_pool_id == "" ? var.ipam_netmask_length == 0 : (var.ipam_netmask_length >= 16 && var.ipam_netmask_length <= 20)
    error_message = "ipam_netmask_length must be 0 when no ipam_pool_id is set, and between 16 and 20 when one is — subnets are carved 8 bits smaller than the VPC block, so a base longer than /20 would produce subnets below AWS's /28 minimum."
  }
}

variable "transit_gateway_id" {
  description = <<-EOT
    Transit gateway the VPC attaches to (create mode). Empty (default) = no attachment,
    local NAT egress only. When set, a TGW VPC attachment is placed on the private
    subnets and a 10.0.0.0/8 route to the TGW is added to every private route table so
    the VPC reaches the rest of the org's address space. Requires an IPAM-allocated CIDR
    (a TGW route domain needs non-overlapping, IPAM-governed prefixes).
  EOT
  type        = string
  default     = ""

  # Overlapping literal /16s across VPCs break TGW routing. Requiring IPAM allocation
  # whenever a VPC joins the transit gateway keeps every attached prefix non-overlapping
  # by construction.
  validation {
    condition     = var.transit_gateway_id == "" || var.ipam_pool_id != ""
    error_message = "transit_gateway_id requires an IPAM-allocated CIDR (set ipam_pool_id) — a raw literal vpc_cidr can overlap another attached VPC and break TGW routing."
  }

  # adopt mode participates in a VPC it does not own, so this create-mode lever has nothing
  # to act on — reject the combination rather than silently ignoring it.
  validation {
    condition     = var.network_mode != "adopt" || var.transit_gateway_id == ""
    error_message = "transit_gateway_id is a create-mode lever and does not apply when network_mode = adopt — the VPC owner runs the attachment for an adopted VPC."
  }
}

variable "centralized_egress" {
  description = <<-EOT
    Route private egress through the transit gateway to a central egress VPC instead of
    a local NAT gateway (create mode). false (default) = local NAT. true = zero NAT
    gateways; the private default route (0.0.0.0/0) points at the TGW. Requires
    transit_gateway_id.
  EOT
  type        = bool
  default     = false

  validation {
    condition     = !var.centralized_egress || var.transit_gateway_id != ""
    error_message = "centralized_egress requires transit_gateway_id — there is nothing to route the default egress to without a transit gateway."
  }

  # adopt mode participates in a VPC it does not own, so this create-mode lever has nothing
  # to act on — reject the combination rather than silently ignoring it.
  validation {
    condition     = var.network_mode != "adopt" || !var.centralized_egress
    error_message = "centralized_egress is a create-mode lever and does not apply when network_mode = adopt — the VPC owner runs egress for an adopted VPC."
  }
}

variable "max_azs" {
  description = "Maximum number of availability zones to use"
  type        = number
  default     = 3
}

variable "availability_zone_ids" {
  description = <<-EOT
    Optional allowlist of availability zone IDs (use1-az1, not us-east-1a), in preference
    order. Empty (the default) keeps the first max_azs zones the region returns, by name. Set,
    the subnets are built in its first max_azs IDs, in order, and subnet i sits in the i-th.
    An ID names the same physical zone in every account while a zone name is remapped per
    account, so pinning the same IDs on the network-owner and workload VPCs lands them in the
    same zones, and a zone AWS adds to the region later never joins the set on its own. For
    an EKS VPC in us-east-1, leave use1-az3 out: EKS does not accept it for control-plane
    subnets. Setting this on an already-applied VPC can move its subnets — review the plan.
    Create mode only: an adopted VPC's subnet zones are the owner's, so adopt mode refuses it
    (set it on shared-network instead).
  EOT
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = length(var.availability_zone_ids) == 0 || (length(var.availability_zone_ids) >= var.max_azs && length(distinct(var.availability_zone_ids)) == length(var.availability_zone_ids))
    error_message = "availability_zone_ids, when set, must list at least max_azs distinct zone IDs: the first max_azs are the zones the subnets are spread across."
  }

  # Create-mode lever: it chooses the zones this component builds subnets in, and an adopted
  # VPC's subnets are the owner's (adopt.tf reads their zones from the subnets themselves).
  validation {
    condition     = var.network_mode != "adopt" || length(var.availability_zone_ids) == 0
    error_message = "availability_zone_ids is a create-mode lever and does not apply when network_mode = adopt — an adopted VPC's subnet zones are the owner's (set it on shared-network instead)."
  }
}

variable "nat_gateways" {
  description = <<-EOT
    Number of NAT gateways for local egress. Must be either 1 (a single shared NAT gateway —
    lowest cost, no per-AZ redundancy) or max_azs (one NAT gateway per zone — full HA). An
    in-between count is not supported: the VPC module ties NAT-gateway count to subnet count,
    so it builds one shared NAT or one per AZ, never an arbitrary number. Ignored under
    centralized_egress (0 NAT gateways). The value equals the number of NAT gateways actually
    deployed.
  EOT
  type        = number
  default     = 1

  # The upstream terraform-aws-modules/vpc module derives NAT-gateway count from
  # single_nat_gateway (1) or one_nat_gateway_per_az (length(azs)) — there is no input for an
  # arbitrary count, and each private route table routes to nat[subnet_index]. A value like 2
  # with max_azs = 3 cannot be honored; left unguarded it silently plans max_azs gateways.
  # Reject it here so the mismatch surfaces at plan with a clear message instead of a silent
  # cost/behavior surprise.
  validation {
    condition     = var.nat_gateways == 1 || var.nat_gateways == var.max_azs
    error_message = "nat_gateways must be 1 (a single shared NAT gateway) or equal to max_azs (one NAT gateway per zone). terraform-aws-modules/vpc couples NAT-gateway count to subnet count, so an in-between value like 2 with max_azs = 3 cannot be built and would otherwise silently plan max_azs gateways. Choose 1 for cost or max_azs for per-AZ HA."
  }

  # NAT gateways are create-mode resources; an adopted VPC's egress belongs to its owner. The
  # default (1) is the sentinel, as with vpc_cidr.
  validation {
    condition     = var.network_mode != "adopt" || var.nat_gateways == 1
    error_message = "nat_gateways is a create-mode lever and does not apply when network_mode = adopt — the network owner runs egress for a shared VPC. Leave it at its default."
  }
}

variable "enable_flow_logs" {
  description = "Enable VPC flow logs to CloudWatch (create mode; the owner logs an adopted VPC)"
  type        = bool
  default     = false

  # The description already said the owner logs an adopted VPC; this makes it true rather than
  # advisory. Setting it under adopt built nothing and reported nothing, which is the silent
  # no-op network_mode's contract says this component never permits.
  validation {
    condition     = var.network_mode != "adopt" || !var.enable_flow_logs
    error_message = "enable_flow_logs is a create-mode lever and does not apply when network_mode = adopt — the network owner logs a shared VPC. Leave it off."
  }
}

variable "permissions_boundary_arn" {
  description = "Permissions-boundary ARN attached to every IAM role this component creates: the flow-log delivery role, in create mode with enable_flow_logs. Empty (default) = no boundary."
  type        = string
  default     = ""

  # IAM refuses a boundary that is not a policy ARN only when the role is
  # created, after a plan that showed nothing wrong.
  validation {
    condition     = var.permissions_boundary_arn == "" || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/.+$", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be empty or an IAM policy ARN: arn:<partition>:iam::<account-id>:policy/<path><name>."
  }

  # Adopt mode creates no role, so a boundary set there would attach to nothing and
  # report nothing: the silent no-op network_mode's contract says this component never
  # permits. Unlike the endpoint levers, empty is an unset state, so the guard can exist.
  validation {
    condition     = var.network_mode != "adopt" || var.permissions_boundary_arn == ""
    error_message = "permissions_boundary_arn is a create-mode input and does not apply when network_mode = adopt — adopt mode creates no role. Leave it empty."
  }
}

variable "enable_s3_gateway_endpoint" {
  description = "Create the S3 gateway endpoint (create mode). Free — no hourly or data-processing charge — and keeps S3/ECR-layer traffic in-VPC, so it is worth keeping on even for a minimal-footprint VPC. Default on. Inert in adopt mode (the owner runs endpoints)."
  type        = bool
  default     = true
}

variable "enable_interface_endpoints" {
  description = "Create the interface endpoint set — ecr.api, ecr.dkr, secretsmanager, ssm, sts, eks-auth, aps-workspaces, and eks (create mode). Paid per endpoint per AZ plus data processing, so a minimal-footprint VPC leaves them off and reaches those services over NAT; turn on for private connectivity. Default on, but live/_envcommon/aws/network.hcl sets it false for every leaf, and a leaf that wants private connectivity sets it true. Inert in adopt mode (the owner runs endpoints)."
  type        = bool
  default     = true
}

variable "enable_eks_interface_endpoint" {
  description = <<-EOT
    Create the EKS API interface endpoint (private DNS for `eks.<region>.amazonaws.com`).
    Keep enabled for normal clusters. Set FALSE for a provisioning hub (an eks-fleet
    management cluster that vends other clusters from inside this VPC): the endpoint's
    private DNS creates a private hosted zone for `eks.<region>.amazonaws.com` that owns
    the whole subtree, so it shadows the IRSA OIDC issuer `oidc.eks.<region>.amazonaws.com`
    (NXDOMAIN) — which breaks data.tls_certificate when the in-VPC runner provisions a
    cluster's OIDC provider. With it off, the EKS API resolves publicly via NAT.
  EOT
  type        = bool
  default     = true
}

# --- adopt-mode inputs ------------------------------------------------------
variable "adopt_vpc_id" {
  description = "VPC ID to adopt (adopt mode). Required when network_mode = adopt."
  type        = string
  default     = ""

  validation {
    condition     = var.network_mode != "adopt" || var.adopt_vpc_id != ""
    error_message = "adopt_vpc_id is required when network_mode = adopt."
  }

  # create builds its own VPC, so an adopt_* reference to a foreign VPC is meaningless
  # there — reject it rather than silently ignoring it.
  validation {
    condition     = var.network_mode != "create" || var.adopt_vpc_id == ""
    error_message = "adopt_vpc_id is an adopt-mode input and does not apply when network_mode = create — create builds its own VPC, so leave it empty."
  }
}

variable "adopt_private_subnet_ids" {
  description = "Private subnet IDs in the adopted VPC (adopt mode). Required, non-empty, when network_mode = adopt."
  type        = list(string)
  default     = []

  validation {
    condition     = var.network_mode != "adopt" || length(var.adopt_private_subnet_ids) > 0
    error_message = "adopt_private_subnet_ids must be non-empty when network_mode = adopt."
  }

  # create builds its own subnets — reject adopt_* references under create mode.
  validation {
    condition     = var.network_mode != "create" || length(var.adopt_private_subnet_ids) == 0
    error_message = "adopt_private_subnet_ids is an adopt-mode input and does not apply when network_mode = create — leave it empty."
  }
}

variable "adopt_public_subnet_ids" {
  description = "Public subnet IDs in the adopted VPC (adopt mode). Empty is valid for a private-only cluster."
  type        = list(string)
  default     = []

  # create builds its own subnets — reject adopt_* references under create mode.
  validation {
    condition     = var.network_mode != "create" || length(var.adopt_public_subnet_ids) == 0
    error_message = "adopt_public_subnet_ids is an adopt-mode input and does not apply when network_mode = create — leave it empty."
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
