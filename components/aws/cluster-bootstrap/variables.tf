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

variable "cluster_name" {
  description = "EKS cluster name"
  type        = string
}

variable "cluster_endpoint" {
  description = "EKS cluster API endpoint"
  type        = string
}

variable "cluster_certificate_authority_data" {
  description = "EKS cluster CA certificate (base64-encoded)"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID for the EKS cluster"
  type        = string
}

variable "network_mode" {
  description = "How the cluster's VPC was provisioned: create (the cluster owns a VPC it built) or adopt (the cluster participates in a VPC owned elsewhere, same- or cross-account via AWS RAM). Published as the network_mode label on the ArgoCD cluster Secret so eks-gitops ApplicationSet generators can select on it unconditionally, and onto the kube-system/network-config ConfigMap the scheme-aware Kyverno load-balancer subnet injection reads. A create cluster carries the ELB role tags load balancer controllers auto-discover, so it publishes no explicit subnet IDs; an adopt cluster must, because RAM hides owner subnet tags from participant accounts."
  type        = string
  default     = "create"

  validation {
    condition     = can(regex("^(create|adopt)$", var.network_mode))
    error_message = "network_mode must be either create or adopt."
  }
}

variable "observability_tier" {
  description = "Which observability substrate this cluster runs. Both tiers run the amazon-cloudwatch-observability addon, which publishes the ContainerInsights metrics this account's alarms read and ships no logs. Both also run the OTel node agent and a gateway serving the same telemetry.monitoring.svc:4317/4318 endpoint, so a tenant chart is byte-identical across tiers and only the gateway's exporters differ. floor: the gateway exports metrics as CloudWatch EMF, logs to CloudWatch Logs and traces to X-Ray, so AWS's own services are the only backends. full: the gateway exports metrics to Amazon Managed Prometheus, logs to Loki and traces to Tempo, and writes no EMF and no CloudWatch Logs, beside the in-cluster stack (Loki, Tempo, kube-state-metrics, grafana-operator) and Amazon Managed Grafana. Published as the observability/tier label on the ArgoCD cluster Secret so eks-gitops ApplicationSet generators can select on it unconditionally: the full-tier generators skip a floor cluster and the floor gateway's generator claims it instead. Defaults to floor — a cluster is born light and opts up."
  type        = string
  default     = "floor"

  validation {
    condition     = can(regex("^(floor|full)$", var.observability_tier))
    error_message = "observability_tier must be either floor or full."
  }
}

variable "private_subnet_ids" {
  description = <<-EOT
    Private subnet IDs of the cluster's VPC. In adopt mode only, published two ways for
    two different readers:

      - Secret annotation network/private-subnet-ids — read by the eks-gitops
        addons-operations-kustomize ApplicationSet to seed Karpenter NodePool subnet
        selectors (an ApplicationSet generator can only see the cluster-registry Secret).
      - ConfigMap CSV kube-system/network-config.private_subnet_ids — read by the
        eks-gitops Kyverno inject-adopt-lb-subnets policy for scheme-aware internal LB
        placement (Kyverno needs an in-cluster resource, not the Secret).

    Left empty in create mode, where subnets are discovered by the kubernetes.io/role/internal-elb
    tag the cluster stamps (and Karpenter discovers the same way).
  EOT
  type        = list(string)
  default     = []
}

variable "public_subnet_ids" {
  description = <<-EOT
    Public subnet IDs of the cluster's VPC. In adopt mode only, published as the ConfigMap
    CSV kube-system/network-config.public_subnet_ids — read by the eks-gitops Kyverno
    inject-adopt-lb-subnets policy for scheme-aware internet-facing LB placement. Not
    published as a Secret annotation: nothing reads one. Left empty in create mode, where
    subnets are discovered by the kubernetes.io/role/elb tag the cluster stamps.
  EOT
  type        = list(string)
  default     = []
}

variable "cilium_version" {
  # Must stay equal to the cilium chartVersion in eks-gitops'
  # applicationsets/addons-networking.yaml. This resource installs the CNI at
  # cluster creation and then never touches it again (ignore_changes = all
  # below), while that ApplicationSet owns it from the first ArgoCD sync
  # onward — so a difference here is not a difference of opinion, it is an
  # upgrade performed on a minutes-old cluster by a second owner. Cilium
  # permits only consecutive minors and requires the newest patch of the
  # current one first, so a skew that crosses a minor is one its own upgrade
  # documentation forbids.
  #
  # The hub is the case this comment exists for. addons-networking excludes
  # `environment In [hub]`, so nothing reconciles the hub's CNI after creation
  # and this default is the only version it will ever run.
  #
  # Both sides sit at 1.20.5, reached from 1.19.11, the newest 1.19 patch, as
  # Cilium's upgrade guide requires. The next minor crossing is a separate
  # decision and has to move both pins in one step; raising only the
  # ApplicationSet would make a fresh cluster jump a minor from an install this
  # resource performed, which is the skew this comment exists to prevent.
  #
  # Renovate watches the pin through the `# helm-chart` marker on its default,
  # and renovate.json holds every update to it for approval on the Dependency
  # Dashboard, so a bump is released by hand together with eks-gitops' rather
  # than raised here alone.
  description = "Cilium Helm chart version. Keep equal to eks-gitops addons-networking."
  type        = string
  default     = "1.20.5" # helm-chart cilium https://helm.cilium.io/
}

variable "cilium_operator_replicas" {
  description = "Number of Cilium operator replicas"
  type        = number
  default     = 2
}

variable "argocd_chart_version" {
  description = "ArgoCD Helm chart version"
  type        = string
  default     = "10.20.4" # helm-chart argo-cd https://argoproj.github.io/argo-helm
}

variable "argocd_sync_impersonation_enabled" {
  description = <<-EOT
    Argo CD sync impersonation (`application.sync.impersonation.enabled` in argocd-cm),
    with enforcement left on. Once on, every sync runs as the ServiceAccount its
    AppProject names for the Application's destination, and a sync whose project names
    none fails. It covers every Application in the cluster. On, it also grants
    argocd-server `impersonate` on those ServiceAccounts, which it needs to show live
    objects; off, that grant does not exist. Turn it on once (a) every AppProject an
    Application syncs through names an identity (this component's do, the
    eks-agent-platform operator's do from the release carrying EAP #409, and any other
    project must), and (b) that operator release has reconciled every Platform.
    docs/runbooks.md, RB-010, checks both, then turns it on. The switch closes a tenant
    granting itself RBAC beyond its tier's eks-agent-platform-tenant-sync ClusterRole,
    and any Application syncing with Argo CD's own rights. eks-gitops' tenant admission
    rules close what RBAC cannot express, as a separate step RB-010 also checks, and
    neither waits for the other.
  EOT
  type        = bool
  default     = false
}

variable "argocd_server_replicas" {
  description = "Number of ArgoCD server replicas"
  type        = number
  default     = 2
}

variable "argocd_repo_replicas" {
  description = "Number of ArgoCD repo server replicas"
  type        = number
  default     = 2
}

variable "argocd_appset_replicas" {
  description = "Number of ArgoCD ApplicationSet controller replicas"
  type        = number
  default     = 2
}

# NO DEFAULT, deliberately. This must be the operator's OWN fork of the addon
# catalog. A default here would let an install whose live/ tree passes no value
# silently sync its app-of-apps from someone else's main branch — an upstream
# commit landing straight on a downstream cluster, unpinned, with the org's own
# fork sitting unused. A missing value must fail the plan, loudly, rather than
# fall back to another repo.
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

variable "enable_portal_reader" {
  description = "Create a read-only portal-reader ServiceAccount + durable token so the portal can register this cluster and watch Platform/Tenant CRs without manual token minting"
  type        = bool
  default     = true
}

variable "tenants_repo_url" {
  description = "SSH URL of the private tenants GitOps repo (e.g. git@github.com:nanohype/tenants.git). When set, cluster-bootstrap registers a read-only deploy key on it and writes the matching ArgoCD repository credential so ArgoCD can pull portal-committed tenant manifests. Empty disables the integration. Requires GITHUB_TOKEN in the environment when set."
  type        = string
  default     = ""
}

variable "enable_agent_platform" {
  description = "Label this cluster into the eks-agent-platform operator ApplicationSet, so eks-gitops installs the operator via GitOps using the per-cluster OIDC/role annotations. Set false to install the operator out of band — e.g. the e2e harness builds and helm-installs the operator from a locally-built ECR image until a release is published, and the GitOps install would otherwise race it for ownership of the operator's resources."
  type        = bool
  default     = true
}

variable "enable_managed_monitoring" {
  description = "Stamp the environment's monitoring endpoints onto the cluster Secret: the Amazon Managed Grafana URL and the AMP endpoint and workspace id, read from the SSM parameters managed-monitoring writes under `/eks-agent-platform/<cluster-name>/managed-monitoring/`, and the Loki and Tempo bucket names cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/`. The dashboards ApplicationSet injects the Grafana URL into the Grafana CR, and the addons-observability ApplicationSet uses the buckets as Loki's and Tempo's S3 backends. Opt-in (default false), mirroring enable_eval_runtime: set true on a cluster whose managed-monitoring and cluster-addons have already applied, with both ordered before this leaf — the reads fail on a cluster that runs neither. Left false, the Grafana CR renders without an external URL and Loki and Tempo keep filesystem storage."
  type        = bool
  default     = false
}


variable "enable_eval_runtime" {
  description = "Republish the eval-runner reports bucket as the eks-agent-platform/eval-reports-bucket cluster-Secret annotation, read from the SSM parameter the eks-agent-platform eval-runtime component writes under `/eks-agent-platform/<cluster-name>/eval-runtime/`. The eval-runner role is bound by EKS Pod Identity, so no role ARN is republished. Requires that component to have applied first. Default false; the eks-gitops operator ApplicationSet tolerates the annotation being absent, so leave it off on clusters without eval-runtime."
  type        = bool
  default     = false
}

variable "enable_velero_backup" {
  description = "Stamp the Velero backup bucket (read from the SSM parameter cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/velero_bucket`) onto the cluster Secret as the velero/backup-bucket annotation, where the addons-velero ApplicationSet reads it as the backup storage location. Opt-in (default false); enable on backup-bearing clusters (staging/production) after cluster-addons has applied with velero_enabled — the enabling live leaves order cluster-addons before cluster-bootstrap. Leave false on clusters without Velero (development/hub), which the addons-velero generator does not target."
  type        = bool
  default     = false
}

variable "enable_external_dns" {
  description = "Stamp this environment's primary domain (read from the SSM parameter the dns component writes under `/eks-agent-platform/<environment>/dns/domain_filter`) onto the cluster Secret as the external-dns/domain-filter annotation, where the addons-external-dns ApplicationSet reads it to scope external-dns to the environment's Route53 zone. Opt-in (default false); enable on clusters with a hosted zone (development/staging/production) after the dns component has applied — the enabling live leaves order dns before cluster-bootstrap. Leave false on the hub, which runs no external-dns."
  type        = bool
  default     = false
}

variable "enable_argo_workflows" {
  description = "Stamp the Argo Workflows artifact bucket (read from the SSM parameter cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/argo_workflows_bucket`) onto the cluster Secret as the argo-workflows/artifact-bucket annotation, where the argo-workflows ApplicationSet reads it as the S3 artifact repository. Opt-in (default false); enable on clusters running Argo Workflows after cluster-addons has applied with argo_workflows_enabled — the enabling live leaves order cluster-addons before cluster-bootstrap. Leave false where Argo Workflows is not run, whose generator does not target those clusters."
  type        = bool
  default     = false
}
