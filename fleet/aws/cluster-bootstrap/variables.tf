# Inputs a provider-opentofu Workspace passes (eks-fleet's Cluster composition,
# second Workspace). Cluster identity comes from the first (cluster-stack)
# Workspace's outputs, surfaced through Cluster.status.

variable "region" {
  description = "AWS region"
  type        = string
}

variable "environment" {
  description = "Environment tier (development, staging, production) — prefixes resource names + tags"
  type        = string
}

variable "team" {
  description = "Owning team (tagging + ownership)"
  type        = string
}

variable "assume_role_arn" {
  description = "Cross-account role to assume for the AWS-side work (agent-iam, data sources). Empty = use the runner's own identity (same-account)."
  type        = string
  default     = ""
}

variable "external_id" {
  description = "sts:ExternalId presented when assuming the cross-account vend role (must match the fleet-vend trust; ignored same-account)"
  type        = string
  default     = "eks-fleet"
}

# --- cluster identity (from cluster-stack outputs / Cluster.status) ----------
variable "cluster_name" {
  description = "EKS cluster name (the vended cluster's resolved name)"
  type        = string
}

variable "cluster_endpoint" {
  description = "EKS cluster API endpoint"
  type        = string

  # Patched from Cluster.status.clusterEndpoint, which is empty until the
  # cluster-stack Workspace reaches Ready. The composition renders this Workspace
  # immediately (function-patch-and-transform can't gate on another resource), so
  # early reconciles run with an empty endpoint — this turns that into a clear
  # "waiting for the cluster" message instead of a cryptic k8s provider error.
  # All status-sourced vars populate together, so guarding the endpoint alone is
  # enough.
  validation {
    condition     = var.cluster_endpoint != ""
    error_message = "cluster_endpoint is empty — the cluster is not Ready yet. This Workspace runs after cluster-stack populates Cluster.status; it converges automatically once the cluster's API endpoint is published."
  }
}

variable "cluster_certificate_authority_data" {
  description = "EKS cluster CA certificate (base64-encoded)"
  type        = string
}

variable "oidc_provider_arn" {
  description = "EKS IAM OIDC provider ARN (for the operator IRSA role + the in-cluster ArgoCD Secret annotation)"
  type        = string
}

variable "oidc_issuer" {
  description = "EKS OIDC issuer host without the https:// scheme (oidc.eks.<region>.amazonaws.com/id/<id>)"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID the cluster lands in"
  type        = string
}

variable "observability_tier" {
  description = "Which observability substrate this cluster runs: floor (the OTel gateway exports metrics as CloudWatch EMF, logs to CloudWatch Logs and traces to X-Ray) or full (it exports them to Amazon Managed Prometheus, Loki and Tempo instead, beside the in-cluster LGTM stack and Amazon Managed Grafana). Threaded to cluster-bootstrap, which publishes it as the ArgoCD cluster-Secret observability/tier label the eks-gitops ApplicationSet generators select on. The eks-fleet Cluster composition patches it from spec.observabilityTier; the default keeps a vended cluster light, and opting up is a deliberate act."
  type        = string
  default     = "floor"

  validation {
    condition     = can(regex("^(floor|full)$", var.observability_tier))
    error_message = "observability_tier must be either floor or full."
  }
}

variable "network_mode" {
  description = "How the cluster's VPC was provisioned: create (self-owned) or adopt (participated, same- or cross-account via RAM). Threaded to cluster-bootstrap, which publishes it as the ArgoCD cluster-Secret network_mode label and onto the kube-system/network-config ConfigMap the scheme-aware Kyverno load-balancer subnet injection reads. The eks-fleet Cluster composition patches it from the network stanza; default create keeps a self-owned VPC's behavior unchanged."
  type        = string
  default     = "create"

  validation {
    condition     = can(regex("^(create|adopt)$", var.network_mode))
    error_message = "network_mode must be either create or adopt."
  }
}

variable "private_subnet_ids" {
  description = "Private subnet IDs of the cluster's VPC. Threaded to cluster-bootstrap, which in adopt mode publishes them as a Secret annotation (Karpenter via addons-operations-kustomize) and a ConfigMap CSV (Kyverno LB injection). Empty in create mode (tag auto-discovery)."
  type        = list(string)
  default     = []
}

variable "public_subnet_ids" {
  description = "Public subnet IDs of the cluster's VPC. Threaded to cluster-bootstrap, which in adopt mode publishes them as a ConfigMap CSV only (Kyverno internet-facing LB injection). Not a Secret annotation — nothing reads one. Empty in create mode."
  type        = list(string)
  default     = []
}

# --- spoke substrate ---------------------------------------------------------
variable "data_kms_key_arn" {
  description = "KMS key ARN (the spoke's secrets-component data CMK) that encrypts agent-iam's model-artifacts + eval-reports buckets at rest. The eks-fleet Cluster composition patches it from the spoke's secrets output — the tofu-native equivalent of the env-tree's dependency.secrets.outputs.kms_key_arn wiring."
  type        = string
}

variable "operator_permissions_boundary_arn" {
  description = "Permissions-boundary ARN the agent-platform operator role is minted with. The composition sets it to the boundary of whichever fleet role runs this Workspace — fleet-vend's for cross-account vends (SSM /eks-fleet/<env>/fleet-vend/vend_permissions_boundary_arn), fleet-hub's for same-account (SSM /eks-fleet/<env>/fleet-hub/hub_permissions_boundary_arn) — because the fleet roles' CreateRole gate rejects an operator role that doesn't carry their ceiling. Empty (default) = no boundary (running outside the fleet gate)."
  type        = string
  default     = ""
}

# --- bootstrap behavior -----------------------------------------------------
variable "enable_agent_platform" {
  description = "Label the cluster into the eks-agent-platform operator ApplicationSet so eks-gitops installs the operator via GitOps from the per-cluster OIDC/role annotations. False installs the operator out of band."
  type        = bool
  default     = true
}

variable "tenants_repo_url" {
  description = "SSH URL of the private tenants GitOps repo. When set, the bootstrap registers a read-only deploy key + ArgoCD repo credential so ArgoCD can pull portal-committed tenant manifests. Empty disables it. Requires GITHUB_TOKEN in the environment when set."
  type        = string
  default     = ""
}

variable "argocd_sync_impersonation_enabled" {
  description = "Argo CD sync impersonation on the vended cluster, threaded to cluster-bootstrap's input of the same name: every sync runs as the ServiceAccount its AppProject names, with enforcement on. Default false. Turn it on only by docs/runbooks.md, RB-010, once its conditions hold on this cluster, through whatever sets this Workspace's variables (eks-fleet's Cluster composition)."
  type        = bool
  default     = false
}

# NO DEFAULT — see the note on the same variable in components/aws/cluster-bootstrap.
variable "gitops_repo_url" {
  description = "GitOps (addon catalog) repository the app-of-apps points at. MUST be this org's own fork — no default; omitting it is an error."
  type        = string

  validation {
    condition     = can(regex("^(https://|git@)", var.gitops_repo_url))
    error_message = "gitops_repo_url must be a git URL (https:// or git@)."
  }
}

variable "gitops_repo_branch" {
  description = "GitOps repository branch"
  type        = string
  default     = "main"
}

variable "tags" {
  description = "Additional tags merged onto every resource"
  type        = map(string)
  default     = {}
}
