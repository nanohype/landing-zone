# cluster-bootstrap

## Envoy AI Gateway seeds

On a cluster that `enable_agent_platform` labels `eks-agent-platform/enabled`, the same apply creates two Secrets Manager secrets, which the eks-gitops catalog reads through its `aws-secrets-manager` ClusterSecretStore:

| Secret | Seeds the encryption of |
|---|---|
| `<cluster_name>-ai-gateway-mcp-session-seed` | Envoy AI Gateway's MCP session ids |
| `<cluster_name>-ai-gateway-file-id-seed` | the Files and Batch ids it hands out |

Each holds `{"seed": "<value>"}`, where the value is 64 random letters and digits, made once and never rotated in place: a new seed voids every id the old one encrypted. The value is an ephemeral `random_password` written through `secret_string_wo` at a fixed `secret_string_wo_version`, so it reaches neither a plan file nor state, and no later apply rewrites it. As the catalog's other cluster-scoped secrets do, both use the account's default Secrets Manager key and no recovery window, so a cluster rebuilt under the same name can recreate them.

Because the seeds share the agent-platform switch and have no recovery window, an apply that turns `enable_agent_platform` off, or that renames the cluster, deletes both at once and for good, and with them every MCP session and every Files and Batch id they encrypted. Nothing recovers those ids: a new seed cannot read them. Keep the switch on for the life of a cluster whose gateway has issued ids.

On a vended cluster the bootstrap Workspace runs as the fleet-vend or eks-fleet-crossplane role, so `fleet-vend` and `fleet-hub` grant each role, and admit in each boundary, exactly the calls the provider makes over a seed's life, on these secrets alone.

## Argo CD projects and their sync identities

Every AppProject this component declares names the ServiceAccount Argo CD syncs as, for every destination it allows (`argocd-projects.tf`):

| Project | Destinations | Syncs as |
|---|---|---|
| `platform` | `tenants-*`, listed first so it wins | `argocd-sync` in the tenant's own namespace, the identity the eks-agent-platform operator writes there |
| `platform` | every other namespace | `argocd:argocd-platform-sync`, bound to cluster-admin, as the catalog's own RBAC requires |
| `app-of-apps` | `argocd` | `argocd:argocd-app-of-apps-sync`, which writes ApplicationSets and reads their events |
| `portal-tenants`, on a cluster wired to the tenants repository (`tenants_repo_url`) | `eks-agent-platform` | `argocd:argocd-portal-tenants-sync`, which writes the tenant chart's namespaced kinds there, and Tenants, and nothing else |

`portal-tenants` admits what eks-agent-platform's `charts/tenant` renders, from the tenants repository alone. The namespaced kinds are Platform, BudgetPolicy, EvalSuite, SLOPolicy, ModelGateway, AgentFleet and SandboxPool, and they land in `eks-agent-platform`, the chart's shared-tier control-plane namespace. Tenant is the only cluster-scoped kind. The chart's dedicated tier, `eap-tenant-<tenant>`, is not admitted: a tenant moved to it needs its namespace admitted and the identity bound there first.

Its identity writes the namespaced kinds through a Role in `eks-agent-platform`, and Tenants through a ClusterRole that names them alone. The operator's Application creates `eks-agent-platform` when Argo CD first syncs it, after this component's first apply. So this component applies the namespace server-side by name alone, with `apply_only`, and never deletes it, which leaves its labels and everything in it to the operator's Application.

eks-gitops' `portal-tenants` Applications sync through `platform` until eks-gitops sets both `project: portal-tenants` and `destination.namespace: eks-agent-platform`. Today they name no destination namespace, and Argo CD matches an empty one against neither the project's destinations nor its `destinationServiceAccounts`, so it would refuse them.

Argo CD ignores these names until `argocd_sync_impersonation_enabled` turns sync impersonation on. It defaults to off, because it covers every Application in the cluster. Turning it on also grants argocd-server `impersonate` on these ServiceAccounts, which it needs to show live objects, and the grant exists only while the switch is on. [RB-010](../../../docs/runbooks.md#rb-010-turning-on-argo-cd-sync-impersonation) says when it may go on, and checks its two conditions first:
- every AppProject an Application syncs through names an identity;
- the eks-agent-platform operator release carrying EAP #409 has reconciled every Platform.

The switch and eks-gitops' tenant admission rules close different holes, so neither waits for the other:
- **The switch** closes two holes: a tenant granting itself RBAC beyond its tier's `eks-agent-platform-tenant-sync` ClusterRole, and any Application syncing with Argo CD's own rights.
- **The admission rules** close what RBAC cannot express:
  - egress policies;
  - pods under other ServiceAccounts, and ServiceAccount tokens;
  - RoleBinding subjects;
  - tampering with the operator's policies;
  - Envoy Gateway's proxy labels;
  - the cross-tenant secret store.

  RB-010 checks them as a step of their own.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_certificate\_authority\_data | EKS cluster CA certificate (base64-encoded) | `string` | n/a | yes |
| cluster\_endpoint | EKS cluster API endpoint | `string` | n/a | yes |
| cluster\_name | EKS cluster name | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| gitops\_repo\_url | GitOps (addon catalog) repository the app-of-apps points at. MUST be this org's own fork — no default; omitting it is an error. | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| vpc\_id | VPC ID for the EKS cluster | `string` | n/a | yes |
| argocd\_appset\_replicas | Number of ArgoCD ApplicationSet controller replicas | `number` | `2` | no |
| argocd\_chart\_version | ArgoCD Helm chart version | `string` | `"10.20.4"` | no |
| argocd\_repo\_replicas | Number of ArgoCD repo server replicas | `number` | `2` | no |
| argocd\_server\_replicas | Number of ArgoCD server replicas | `number` | `2` | no |
| argocd\_sync\_impersonation\_enabled | Argo CD sync impersonation (`application.sync.impersonation.enabled` in argocd-cm),<br/>with enforcement left on. Once on, every sync runs as the ServiceAccount its<br/>AppProject names for the Application's destination, and a sync whose project names<br/>none fails. It covers every Application in the cluster. On, it also grants<br/>argocd-server `impersonate` on those ServiceAccounts, which it needs to show live<br/>objects; off, that grant does not exist. Turn it on once (a) every AppProject an<br/>Application syncs through names an identity (this component's do, the<br/>eks-agent-platform operator's do from the release carrying EAP #409, and any other<br/>project must), and (b) that operator release has reconciled every Platform.<br/>docs/runbooks.md, RB-010, checks both, then turns it on. The switch closes a tenant<br/>granting itself RBAC beyond its tier's eks-agent-platform-tenant-sync ClusterRole,<br/>and any Application syncing with Argo CD's own rights. eks-gitops' tenant admission<br/>rules close what RBAC cannot express, as a separate step RB-010 also checks, and<br/>neither waits for the other. | `bool` | `false` | no |
| cilium\_operator\_replicas | Number of Cilium operator replicas | `number` | `2` | no |
| cilium\_version | Cilium Helm chart version. Keep equal to eks-gitops addons-networking. | `string` | `"1.20.5"` | no |
| enable\_agent\_platform | Label this cluster into the eks-agent-platform operator ApplicationSet, so eks-gitops installs the operator via GitOps using the per-cluster OIDC/role annotations. Set false to install the operator out of band — e.g. the e2e harness builds and helm-installs the operator from a locally-built ECR image until a release is published, and the GitOps install would otherwise race it for ownership of the operator's resources. | `bool` | `true` | no |
| enable\_argo\_workflows | Stamp the Argo Workflows artifact bucket (read from the SSM parameter cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/argo_workflows_bucket`) onto the cluster Secret as the argo-workflows/artifact-bucket annotation, where the argo-workflows ApplicationSet reads it as the S3 artifact repository. Opt-in (default false); enable on clusters running Argo Workflows after cluster-addons has applied with argo\_workflows\_enabled — the enabling live leaves order cluster-addons before cluster-bootstrap. Leave false where Argo Workflows is not run, whose generator does not target those clusters. | `bool` | `false` | no |
| enable\_eval\_runtime | Republish the eval-runner reports bucket as the eks-agent-platform/eval-reports-bucket cluster-Secret annotation, read from the SSM parameter the eks-agent-platform eval-runtime component writes under `/eks-agent-platform/<cluster-name>/eval-runtime/`. The eval-runner role is bound by EKS Pod Identity, so no role ARN is republished. Requires that component to have applied first. Default false; the eks-gitops operator ApplicationSet tolerates the annotation being absent, so leave it off on clusters without eval-runtime. | `bool` | `false` | no |
| enable\_external\_dns | Stamp this environment's primary domain (read from the SSM parameter the dns component writes under `/eks-agent-platform/<environment>/dns/domain_filter`) onto the cluster Secret as the external-dns/domain-filter annotation, where the addons-external-dns ApplicationSet reads it to scope external-dns to the environment's Route53 zone. Opt-in (default false); enable on clusters with a hosted zone (development/staging/production) after the dns component has applied — the enabling live leaves order dns before cluster-bootstrap. Leave false on the hub, which runs no external-dns. | `bool` | `false` | no |
| enable\_managed\_monitoring | Stamp the environment's monitoring endpoints onto the cluster Secret: the Amazon Managed Grafana URL and the AMP endpoint and workspace id, read from the SSM parameters managed-monitoring writes under `/eks-agent-platform/<cluster-name>/managed-monitoring/`, and the Loki and Tempo bucket names cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/`. The dashboards ApplicationSet injects the Grafana URL into the Grafana CR, and the addons-observability ApplicationSet uses the buckets as Loki's and Tempo's S3 backends. Opt-in (default false), mirroring enable\_eval\_runtime: set true on a cluster whose managed-monitoring and cluster-addons have already applied, with both ordered before this leaf — the reads fail on a cluster that runs neither. Left false, the Grafana CR renders without an external URL and Loki and Tempo keep filesystem storage. | `bool` | `false` | no |
| enable\_portal\_reader | Create a read-only portal-reader ServiceAccount + durable token so the portal can register this cluster and watch Platform/Tenant CRs without manual token minting | `bool` | `true` | no |
| enable\_velero\_backup | Stamp the Velero backup bucket (read from the SSM parameter cluster-addons writes under `/eks-agent-platform/<cluster-name>/cluster-addons/velero_bucket`) onto the cluster Secret as the velero/backup-bucket annotation, where the addons-velero ApplicationSet reads it as the backup storage location. Opt-in (default false); enable on backup-bearing clusters (staging/production) after cluster-addons has applied with velero\_enabled — the enabling live leaves order cluster-addons before cluster-bootstrap. Leave false on clusters without Velero (development/hub), which the addons-velero generator does not target. | `bool` | `false` | no |
| gitops\_repo\_branch | GitOps repository branch | `string` | `"main"` | no |
| network\_mode | How the cluster's VPC was provisioned: create (the cluster owns a VPC it built) or adopt (the cluster participates in a VPC owned elsewhere, same- or cross-account via AWS RAM). Published as the network\_mode label on the ArgoCD cluster Secret so eks-gitops ApplicationSet generators can select on it unconditionally, and onto the kube-system/network-config ConfigMap the scheme-aware Kyverno load-balancer subnet injection reads. A create cluster carries the ELB role tags load balancer controllers auto-discover, so it publishes no explicit subnet IDs; an adopt cluster must, because RAM hides owner subnet tags from participant accounts. | `string` | `"create"` | no |
| observability\_tier | Which observability substrate this cluster runs. Both tiers run the amazon-cloudwatch-observability addon, which publishes the ContainerInsights metrics this account's alarms read and ships no logs. Both also run the OTel node agent and a gateway serving the same telemetry.monitoring.svc:4317/4318 endpoint, so a tenant chart is byte-identical across tiers and only the gateway's exporters differ. floor: the gateway exports metrics as CloudWatch EMF, logs to CloudWatch Logs and traces to X-Ray, so AWS's own services are the only backends. full: the gateway exports metrics to Amazon Managed Prometheus, logs to Loki and traces to Tempo, and writes no EMF and no CloudWatch Logs, beside the in-cluster stack (Loki, Tempo, kube-state-metrics, grafana-operator) and Amazon Managed Grafana. Published as the observability/tier label on the ArgoCD cluster Secret so eks-gitops ApplicationSet generators can select on it unconditionally: the full-tier generators skip a floor cluster and the floor gateway's generator claims it instead. Defaults to floor — a cluster is born light and opts up. | `string` | `"floor"` | no |
| private\_subnet\_ids | Private subnet IDs of the cluster's VPC. In adopt mode only, published two ways for<br/>two different readers:<br/><br/>  - Secret annotation network/private-subnet-ids — read by the eks-gitops<br/>    addons-operations-kustomize ApplicationSet to seed Karpenter NodePool subnet<br/>    selectors (an ApplicationSet generator can only see the cluster-registry Secret).<br/>  - ConfigMap CSV kube-system/network-config.private\_subnet\_ids — read by the<br/>    eks-gitops Kyverno inject-adopt-lb-subnets policy for scheme-aware internal LB<br/>    placement (Kyverno needs an in-cluster resource, not the Secret).<br/><br/>Left empty in create mode, where subnets are discovered by the kubernetes.io/role/internal-elb<br/>tag the cluster stamps (and Karpenter discovers the same way). | `list(string)` | `[]` | no |
| public\_subnet\_ids | Public subnet IDs of the cluster's VPC. In adopt mode only, published as the ConfigMap<br/>CSV kube-system/network-config.public\_subnet\_ids — read by the eks-gitops Kyverno<br/>inject-adopt-lb-subnets policy for scheme-aware internet-facing LB placement. Not<br/>published as a Secret annotation: nothing reads one. Left empty in create mode, where<br/>subnets are discovered by the kubernetes.io/role/elb tag the cluster stamps. | `list(string)` | `[]` | no |
| tenants\_repo\_url | SSH URL of the private tenants GitOps repo (e.g. git@github.com:nanohype/tenants.git). When set, cluster-bootstrap registers a read-only deploy key on it and writes the matching ArgoCD repository credential so ArgoCD can pull portal-committed tenant manifests. Empty disables the integration. Requires GITHUB\_TOKEN in the environment when set. | `string` | `""` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| argocd\_namespace | ArgoCD namespace |
| cilium\_version | Deployed Cilium version |
| portal\_reader\_sa | ServiceAccount the portal's tenant watcher authenticates as (read-only on Platform/Tenant CRs) |
| portal\_reader\_token | Durable bearer token for portal-reader. Feed to the portal cluster registration with the cluster endpoint + CA so no manual token minting is needed. |
<!-- END_TF_DOCS -->
