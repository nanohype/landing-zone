# Architecture

Design decisions, dependency graph, and structural overview of the landing-zone infrastructure.

## Design Rationale

### Why OpenTofu (not Terraform)

OpenTofu is the open-source fork of Terraform, free from licensing restrictions. The codebase requires `>= 1.11.0` and uses native S3 state locking (`use_lockfile`), removing the need for a DynamoDB lock table.

### Why Terragrunt

Terragrunt provides DRY environment management on top of OpenTofu:
- **Single provider/backend config** -- the root `root.hcl` generates `provider.tf` and `backend.tf` for every component
- **Dependency orchestration** -- `dependency` blocks in `_envcommon/aws/` wire outputs between components without hardcoding
- **Environment parity** -- same components, different inputs per environment

### Why Components (not a Monolith)

Each component has independent state, independent plan/apply, and independent blast radius. A failed `druid` apply does not block `observability`. Components can be deployed in parallel where dependencies allow.

### Why Multi-Tenant via `for_each`

The `for_each` pattern over a `tenants` map gives each tenant isolated AWS resources while sharing the same OpenTofu module code. Adding a tenant is a map entry, not a new module call. Resources are named with the tenant key, making them easy to identify and delete. This pattern is used in four components: `druid`, `pipeline`, `governance` and `tenant-substrate`.

## Dependency Graph

```
                    +-----------+
                    |  network  |
                    +-----+-----+
                          |
                    +-----v-----+
                    |  cluster  |
                    +-----+-----+
                          |
         +----------------+----------------+
         |                |                |
    +----v------+   +-----v------+  +------v----------+
    |  druid*   |   | governance |  | cluster-addons  |
    | pipeline* |   |observability| |cluster-bootstrap|
    +-----------+   |  secrets   |  +-----------------+
                    |tenant-sub* |
                    +------------+

  * = also depends on network (vpc_id, private_subnet_ids)

  Standalone (no dependencies):
  backup, break-glass, service-quotas, cost, dns, github-oidc

  Organization layer (management account only):
  org-identity, org-security, org-compliance
  org-cost, org-networking, org-scp

  Agent-platform subsystem (depends on cluster):
  agent-iam (operator role + tenant boundary);
  tenant-substrate provisions a tenant's declared
  datastores from its Platform CR

  Fleet / portal subsystem (cross-account, hub-side):
  fleet-hub -> fleet-vend; portal-hub -> portal-spoke,
  fleet-unwedge; managed-monitoring (AMP/AMG on the hub)

  Network-owner account (cross-account adopt topology):
  shared-network -> workload network (adopt mode, via RAM);
  egress-network (central egress hub behind the org TGW)
```

### Dependency Details

| Component | Depends On | Receives |
|-----------|-----------|----------|
| **network** | -- | -- |
| **shared-network** | -- (org IPAM pool discovered by tag, cross-account via RAM) | -- |
| **egress-network** | -- (org TGW RAM-shared in; `org-networking` owns the static default route) | -- |
| **cluster** | network | vpc_id, private_subnet_ids, public_subnet_ids |
| **cluster-addons** | cluster | cluster_name |
| **cluster-bootstrap** | cluster | cluster_name, cluster_endpoint, cluster_certificate_authority_data |
| **druid** | network, cluster | vpc_id, private_subnet_ids, private_subnet_azs, cluster_sg_id, cluster_name |
| **pipeline** | network, cluster | vpc_id, private_subnet_ids, cluster_sg_id, cluster_name |
| **governance** | cluster | cluster_sg_id, cluster_name |
| **observability** | cluster | cluster_name |
| **secrets** | cluster | cluster_name |
| **agent-iam** | cluster | oidc_provider_arn, oidc_issuer, operator_permissions_boundary_arn (optional) |
| **tenant-substrate** | network, cluster | vpc_id, private_subnet_ids, private_subnet_azs, cluster_sg_id, cluster_name — provisions each tenant's declared datastores (`var.tenants` rendered from the Platform CRs) |
| **fleet-hub** | cluster | oidc_provider_arn, oidc_issuer |
| **fleet-vend** | fleet-hub | hub_role_arn, external_id |
| **fleet-unwedge** | portal-hub | portal_role_arn, external_id |
| **portal-hub** | cluster | oidc_provider_arn, oidc_issuer, state_bucket_name |
| **portal-spoke** | portal-hub | portal_hub_role_arn, external_id |
| **managed-monitoring** | cluster | cluster_name |
| **github-oidc** | -- | -- |
| **backup** | -- | -- |
| **break-glass** | -- | -- |
| **service-quotas** | -- | -- |
| **cost** | -- | -- |
| **dns** | -- | -- |

## Layer Breakdown

### Organization Layer

Components deployed once in the management account to establish cross-account governance and shared infrastructure. They are applied from the owner's private management repository, which sources them from this one at a pinned commit; `live/aws/management/` here is their reference wiring (`live/aws/management/README.md`).

| Component | What it provisions |
|-----------|--------------------|
| **org-identity** | IAM Identity Center (SSO) -- permission sets, groups, account assignments |
| **org-security** | GuardDuty (S3/EKS/malware/RDS/Lambda), Security Hub (CIS + AWS Foundational) |
| **org-compliance** | Shared KMS, organization CloudTrail, AWS Config rules + conformance packs |
| **org-cost** | Organization budget, cost categories, anomaly detection, CUR 2.0 export |
| **org-networking** | Transit Gateway + RAM sharing, IPAM, Route53 Resolver rules |
| **org-scp** | The guardrail SCPs and the operator's own, each attached only to the OUs and accounts its targets name |
| **org-backup** | Delegated backup administrator + an organization backup policy, so coverage is a property of the org rather than of each account remembering |

### Network Layer

**Component:** `network`

Provisions the network foundation for each environment:

- VPC with configurable CIDR (literal or IPAM-drawn), `create` or `adopt` mode
- Subnet tiers: public, private (across AZs)
- NAT gateways (1/2/3 by environment), or centralized egress via the transit gateway
- VPC endpoints (optional, via the shared `eks-vpc-endpoints` module)
- VPC flow logs (staging + production)

In `adopt` mode the component builds nothing — it resolves an existing VPC and subnet IDs
(same-account or cross-account via RAM) and re-exports them through the same outputs, with a
consumer-side preflight that fails at `plan` if an adopted subnet is outside the VPC or its
route table lacks a live default egress route. The S3 gateway route is not visible to it (the
provider's route-table data source omits VPC endpoint routes), so the owner asserts that half.

### Shared Network Layer

**Component:** `shared-network` (network-owner account)

The owner side of the cross-account `adopt` topology. A central network-owner account runs
one shared VPC per environment and RAM-shares its subnets to the workload accounts that adopt
them — the seam that lets a workload cluster participate in a VPC it does not own:

- VPC with an IPAM-drawn CIDR (from the org env sub-pool, discovered by tag)
- the full private endpoint set (owner-run — a participant cannot endpoint a foreign VPC)
- owner-run egress (local NAT or a transit gateway to a central egress hub)
- ELB role tags only, deliberately no per-cluster ownership tag (a shared VPC binds to no
  single cluster)
- RAM share of the subnets to `consumer_account_ids`, plus owner-side contract `check` blocks

The workload account then runs `network` in `adopt` mode against the shared subnet IDs and a
`cluster` with `stamp_subnet_tags = false`. See `components/aws/shared-network/README.md` for
the full owner↔consumer contract.

### Egress Network Layer

**Component:** `egress-network` (network-owner account, hub slot)

The central-egress hub — the far side of `centralized_egress`. When a spoke VPC (a create-mode
`network` or a `shared-network` owner VPC) sets `centralized_egress = true`, it drops local NAT
and points its private default route (`0.0.0.0/0`) at the org transit gateway. This hub
terminates that traffic and carries it to the internet: a small dedicated-CIDR VPC with NAT
gateways, a cross-account TGW attachment, and the return route (`spoke_supernet_cidr → TGW`).

Responsibility is split: this participant-side component builds the VPC, NAT, and attachment
and publishes `tgw_attachment_id`; the static `0.0.0.0/0` route in the TGW's route table is
owned by `org-networking` (a TGW participant cannot write the shared TGW's route tables). There
is exactly one egress hub per transit gateway — the org runs a single TGW, so a single hub
serves every environment, which means development/staging/production share its NAT source IPs
and port capacity. See `components/aws/egress-network/README.md` for the full path trace and
the shared-hub blast-radius discussion.

### Cluster Layer

**Components:** `cluster`, `cluster-bootstrap`, `cluster-addons`

| Component | What it provisions |
|-----------|--------------------|
| **cluster** | EKS control plane and its managed add-ons, Karpenter, system node group, access entries |
| **cluster-bootstrap** | Helm-based Cilium CNI + ArgoCD bootstrap, and on an agent-platform cluster the Envoy AI Gateway's two encryption seeds in Secrets Manager |
| **cluster-addons** | Pod Identity roles for Velero, OpenCost, KEDA, Argo Events/Workflows |

`cluster-bootstrap` is the GitOps boundary -- after bootstrap, ArgoCD manages in-cluster workloads from `eks-gitops`.

### Workload Layer

Multi-tenant components take a `var.tenants` map and provision an isolated set of
resources per tenant. A tenant's stateful substrate is a declaration rather than a
component: it is written on `Platform.spec.datastores` and provisioned by
`tenant-substrate`, so adding a tenant edits a map, not the tree.

| Component | Per-Tenant Resources | Team |
|-----------|---------------------|------|
| **druid** | Aurora MySQL (Serverless v2), MSK cluster, S3 buckets, Secrets Manager, SSM parameters, Pod Identity roles | data-platform |
| **pipeline** | AWS Batch compute, S3 data lake (raw/staging/curated), Glue catalog, MSK, Step Functions, Pod Identity roles | data-platform |
| **governance** | S3 audit/guardrail buckets, DynamoDB, EventBridge, Pod Identity roles | security |
| **tenant-substrate** | Aurora / DynamoDB / S3 / SQS / ElastiCache (TLS + AUTH) / MSK from `Platform.spec.datastores`, each tagged `PlatformId` for cost attribution | per-tenant |

### Operational Layer

| Component | Purpose | Team |
|-----------|---------|------|
| **observability** | CloudWatch alarms (CPU, memory, node count, API errors), dashboards, severity SNS notification topics + their ARNs on the `/eks-agent-platform/` contract | sre |
| **secrets** | KMS customer-managed keys + Secrets Manager (External Secrets Operator reads them with a `cluster-addons` Pod Identity role) | security |
| **backup** | AWS Backup plans with configurable schedules/retention, vault lock for production. Selects by `BackupPolicy` tag — see [What backs up what](#what-backs-up-what) | sre |
| **break-glass** | Emergency access IAM roles with SNS alerts on assumption | security |
| **service-quotas** | CloudWatch alarms for service quota utilization | platform |
| **cost** | AWS Budgets alerts, Cost Anomaly Detection | finops |
| **dns** | Route53 zones, subdomain delegation, ACM certificates | platform |
| **github-oidc** | GitHub Actions OIDC provider + deploy role trusted from named contexts (`environment:development`, `environment:staging`, `environment:production`, `environment:e2e`) in named repos — never `environment:plan` or `environment:drift`, a tag ref, or a bare `:*` — plus a read-only plan role trusted from `environment:plan` in the development-only account and exactly `environment:drift` (main-only, landing-zone only) in any account holding staging or production, enforced against every environment the account holds (`account_environments`, read from the tree by envcommon) rather than the leaf's directory, and refused in the hub, org and shared accounts, an optional permissions boundary on the deploy, plan and ECR Public pull roles (allow-all, denying the session's direct self-modification, boundary removal, role assumption, IAM users/keys, Organizations/account writes and disabling audit services; required for `AdministratorAccess`/`IAMFullAccess`; a guard, not containment — see threat-model.md §1), and an optional ECR Public pull role whose only permissions mint a public.ecr.aws token; no long-lived keys | platform |
| **managed-monitoring** | Amazon Managed Prometheus + Amazon Managed Grafana (SSO role associations, AMP/CloudWatch read), Grafana URL/AMP endpoint published to SSM. Deployed per environment — each workload environment runs its own for that environment's cluster, and the hub runs one for its own. | *(required input)* |
| **private-dns** | Private hosted zones for a workload account, `create` or `adopt` mode, associated to the shared Route53 profile | platform |
| **shared-dns** | Owner side of private DNS: the hosted zones plus the Route53 profile the workload accounts adopt | platform |
| **shared-backup** | Owner side of central backup — the destination vault a workload account's plan copies into, in a second account. See [What backs up what](#what-backs-up-what) | sre |
| **shared-observability** | Fleet-wide destination for alarm delivery, so a spoke's alarms reach one place rather than each account's own topic | sre |

### What backs up what

There are two backup systems, and the split is forced rather than chosen. Knowing which owns
what is the difference between "we have backups" and "we have backups of the thing that broke".

| | AWS Backup | Velero |
|---|---|---|
| covers | tenant datastores — databases, key-value tables, object stores, streams | Kubernetes API objects and persistent-volume snapshots |
| selected by | the `BackupPolicy` tag | Velero's own schedules, in-cluster |
| owned by | `backup` (per account) + `org-backup` (org-wide floor) + `shared-backup` (the central vault) | the `velero` addon, with an S3 bucket from `cluster-addons` |
| durable copy | a second account, on a multi-region CMK, under the conditions below | the cluster's own account and region, unless opted in below |

**When the durable copy exists, and what it survives.** While `live/aws/backup/account.hcl`
carries its placeholder id, `live/_envcommon/aws/backup.hcl` composes no vault ARN: no plan
rule carries a copy action, and recovery points stay in each account's own vault. Once it
names the backup account, every plan rule copies to the central vault there, and the copy
outlives the account that produced it. It outlives a region only when the vault's region,
which `live/aws/backup/us-east-1/region.hcl` sets, differs from the workloads'.

**AWS Backup cannot cover cluster state.** It has no EKS resource type, so no amount of tagging
makes it capture a Deployment, a ConfigMap or a CRD. And nothing stamps `BackupPolicy` on the
EBS volumes behind cluster PVs — the `gp3` StorageClass carries no tag spec — so the volumes are
not reached either. Velero is the only thing covering that layer. Conversely Velero has no
visibility into an RDS instance or a DynamoDB table. Neither system is a superset of the other.

**Cluster-state backups do not get the durability the datastores get, by default.**
`shared-backup` exists because "a backup that lives only in the account it protects is one
account event away from being gone with the thing it protected" — and that describes the Velero
bucket exactly. Set `velero_backup_policy` on `cluster-addons` to a plan key to bring it into the
same substrate: the plan copies its recovery points to the central vault, under the
conditions above. Default off, because it costs money and no one should discover that on a
bill.

**A persistent volume's snapshot stays in the cluster's account and region.** Under
EnableCSI, which eks-gitops sets, Velero snapshots a volume through the CSI snapshot
controller that `cluster` installs as an EKS add-on: the EBS CSI driver takes an EBS
snapshot, and the backup in the bucket records which one. `velero_backup_policy` copies the
bucket, not the snapshots, so the central vault holds a volume's data only where Velero moves
snapshot data into the bucket (its `snapshotMoveData` option). The driver tags each snapshot
`kubernetes.io/cluster/<cluster>` = `owned`, as it tags each volume, so a snapshot that
outlives its cluster can be found and deleted by that tag: the e2e teardown in
`scripts/e2e.sh` deletes them, and `.github/workflows/destroy.yml` does not.

**A cluster's own restore points are not meant to outlive it.** Clusters here are agent-managed
and often short-lived — an eks-fleet `Cluster` with `ttlDays > 0` is tagged `Lifecycle=ephemeral`
and the hub reaper deletes it on expiry — so a bucket that refuses to be emptied does not protect
a disposable cluster, it strands one, with the VPC and NAT gateways still billing. Hence `force_destroy_buckets` on
`agent-iam`, `cluster-addons` (Velero included), `model-import`, `druid`, `pipeline`,
`governance` and `tenant-substrate`: unconditional in development, opt-in elsewhere.

The lever opens every teardown gate the component has — bucket `force_destroy`, Aurora's final
snapshot and deletion protection, DynamoDB deletion protection, Secrets Manager's recovery
window — because AWS spreads those across resources the dependency graph does not join, so a
partially-gated component empties its data and then wedges on what it still protects.
`scripts/check-teardown-gates.py` holds that in CI.

The opt-in is inherently two acts rather than one flag, because none of those attributes take
effect until a successful apply has landed them in state. Permitting a destroy and performing one cannot
be the same command. And the two mechanisms compose in the right order: if cluster state has to
survive the cluster, `velero_backup_policy` puts the durable copy in the central vault, and only
then is emptying the local bucket free. Refusing to delete a local copy was never durability.

**S3 needs versioning to be backed up at all.** AWS Backup requires S3 Versioning on the bucket,
so both producers withhold the `BackupPolicy` tag from an unversioned bucket rather than tagging
it and letting every backup job fail — a tag that promises protection it cannot deliver is worse
than no tag, because it reads as covered. Consequence: suspending versioning on an `objectStore`
datastore opts it out of central backup.

### Agent-Platform Layer

The IAM substrate the `eks-agent-platform` operator runs on. `agent-iam` mints
the operator role and the tenant permissions boundary; the operator then mints
each tenant's role, binds the `tenant-runtime` ServiceAccount to it via **EKS
Pod Identity** (not raw IRSA), and generates the tenant's datastore-access and
capability-access policies from its Platform CR. The stores themselves are
provisioned by the generic `tenant-substrate` component from the same
declaration — there is no per-app substrate component.

| Component | What it provisions | Team |
|-----------|--------------------|------|
| **agent-iam** | Operator IRSA role (mints tenant roles under `/eks-agent-platform/tenants/`, boundary-gated), tenant permissions boundary + baseline policy (with `enforce_tenant_tags`, the boundary also denies every other Platform's `PlatformId`-tagged resources), model-artifacts + eval-reports S3 buckets, operator SSM parameters | platform |
| **tenant-substrate** | Per-tenant Aurora / DynamoDB / S3 / SQS / ElastiCache / MSK provisioned from `Platform.spec.datastores` (`var.tenants` rendered from the Platform CRs) — datastores + security groups only; the tenant IAM is the operator's. Each store carries `PlatformId` so its spend reaches a tenant in Cost Explorer and CUR | per-tenant |
| **model-import** | Import-time substrate for Bedrock Custom Model Import: the S3 staging bucket open-weight files land in, and the role Bedrock assumes to read them. Open-weight models then serve through the ordinary Bedrock runtime, with no GPU nodes | platform |
| **bedrock-guardrail** | The account's one Bedrock guardrail for the agent platform (content filters on prompts and responses, a prompt-attack filter on prompts, and a personal-information filter set for prompts and responses apart) and its numbered version, published to SSM for Bedrock callers. agent-iam's `enforce_bedrock_guardrail` holds every tenant model call to one of its numbered versions, off until every caller sends it | platform |

### Fleet & Portal Layer

Cross-account, hub-side subsystems for vending and reaching fleet clusters. Roles
are path-scoped to `/eks-fleet/` and capped by permissions boundaries; the vend
role's `CreateRole` is gated on the boundary condition (see the [Threat Model](threat-model.md), §5).

| Component | What it provisions | Team |
|-----------|--------------------|------|
| **fleet-hub** | Hub-side `eks-fleet-crossplane` IRSA role + the S3 bucket holding vended clusters' OpenTofu state; publishes `hub_permissions_boundary_arn` to SSM | platform |
| **fleet-vend** | Cross-account role the hub assumes to provision a spoke cluster; permissions boundary + path-scoped, `iam:PermissionsBoundary`-conditioned role creation | platform |
| **fleet-unwedge** | Cross-account, delete-only break-glass role (tag-conditioned to `ProvisionedBy=eks-fleet`) that portal assumes to tear down a wedged vend | platform |
| **portal-hub** | Portal worker IRSA role (assumes portal-spoke roles cross-account) + portal OpenTofu state bucket + boundary | platform |
| **portal-spoke** | Per-account read-only role (`eks:Describe*/List*`) the portal worker assumes from the hub, ExternalId-gated | platform |

> **Status:** `fleet-hub` and `managed-monitoring` are wired into the
> `live/aws/fleet/.../hub/` tree. `fleet-vend` is the spoke-side role provisioned
> per-account by the fleet factory, so it is intentionally not in the static
> `live/` tree. `portal-hub`, `portal-spoke`, and `fleet-unwedge` (the "portal
> triangle") are authored and CI-validated but not yet wired into any `live/`
> environment — they have no live inputs supplied yet.

## Environment Differentiation

| Setting | development | staging | production |
|---------|-----|---------|------------|
| NAT gateways | 1 | 2 | 3 (HA) |
| VPC flow logs | Off | On | On |
| Cluster public API | Yes | No | No |
| System node range | 2 | 2-6 | 3-9 |
| System node disk | 50 GB | 100 GB | 100 GB |
| Cilium operator replicas | 1 | 2 | 2 |
| ArgoCD replicas | 1 | 2 | 2 |
| Druid RDS ACU range | 0.5-4 | 0.5-8 | 2-16 |
| Druid MSK | Disabled | Enabled | Enabled |
| Druid deletion protection | Off | On | On |
| Druid backup retention | 3 days | 7 days | 35 days |
| Data classification | internal | internal | confidential |

## GitOps Boundary

```
+----------------------------------+     +------------------------------+
|          landing-zone            |     |       eks-gitops         |
|          (this repo)             |     |                              |
|                                  |     |                              |
|  OpenTofu + Terragrunt           |     |  ArgoCD ApplicationSets     |
|                                  |     |                              |
|  Manages:                        |     |  Manages:                    |
|  - Cloud resources (VPC, EKS,    |     |  - Kubernetes workloads      |
|    databases, storage, IAM)      |     |  - Helm releases             |
|  - Cilium CNI (bootstrap)       |     |  - ConfigMaps, Secrets       |
|  - ArgoCD (bootstrap)           |     |  - Ingress, Services         |
|  - Pod Identity roles           |     |  - CRDs, Operators           |
+----------------------------------+     +------------------------------+
              |                                       |
              |         cluster-bootstrap             |
              |<------- is the handoff point -------->|
              |                                       |
```

After `cluster-bootstrap` deploys Cilium and ArgoCD, ArgoCD watches the GitOps repo and reconciles all in-cluster resources.

## Security Model

### CI/CD Authentication

GitHub Actions assumes its roles via OIDC federation -- no long-lived credentials. ci.yml's plan job assumes the `AWS_ROLE_ARN` secret on the `plan` environment, drift.yml the plan role of each leaf's account from `DRIFT_PLAN_ROLE_ARNS`, a secret on the main-only `drift` GitHub Environment, deploy.yml and destroy.yml the `DEPLOY_ROLE_ARN` secret on the GitHub Environment they declare, and e2e.yml the `E2E_AWS_ROLE_ARN` secret on `e2e`. Each role's trust policy is scoped to the repository.

### Pod Authentication (EKS Pod Identity)

The `modules/aws/workload-identity/` module creates IAM roles for service accounts using **EKS Pod Identity**: each role's trust policy targets `pods.eks.amazonaws.com` (not an OIDC provider) and is bound to an exact (cluster, namespace, service-account) through an EKS Pod Identity association. A `tofu test` gate asserts the trust stays Pod-Identity-only. Every pod role this repository mints comes from it, each tenant's roles in `druid`, `pipeline` and `governance` included, with three exceptions. The agent-platform operator (`agent-iam`), the eks-fleet Crossplane runner (`fleet-hub`) and the portal worker (`portal-hub`) are IRSA roles: each trusts the OIDC provider of the cluster its pod runs in, for one service account. `tenant-substrate` mints no role; the operator creates each agent-platform tenant's role at runtime, under the path and permissions boundary `agent-iam` sets. The one web-identity trust from outside a cluster is GitHub Actions CI federation. See the [Threat Model](threat-model.md) for the reasoning.

### Guardrails

The `org-scp` component ships nine guardrail SCPs in `components/aws/org-scp/guardrails.tf`, among them the ones that prevent disabling audit logging, leaving the organization, or using unapproved regions. Each is created attached to nothing: `guardrail_targets` binds a guardrail to OU or account ids, and binding one is the operator's act. The operator's own SCPs go in `policies`, each with the ids it attaches to, and may not reuse a guardrail's name. `tofu test` holds each guardrail to its exact Deny statements.

### Emergency Access

The `break-glass` component provisions emergency access IAM roles with SNS alerts on assumption and a configurable `max_session_duration` (default 1 hour).

### SSO / Identity

The `org-identity` component manages IAM Identity Center -- permission sets, groups, and account assignments. The set is defined in the org-identity leaf rather than listed here, because a list of them is a count that goes stale at the next one added: `grep -n '^    [A-Za-z].* = {' live/aws/management/*/org/org-identity/terragrunt.hcl` answers it, here for the reference wiring and in the management repository for the applied set.

## State Management

State lives in S3 (versioned, AES-256 encrypted) with native conditional-write locking (`use_lockfile`). Buckets are named `{account_id}-{region}-tfstate` and created by `scripts/init-backend-aws.sh`; a leaf's state key is its environment and then its path under `live/`, `{environment}/aws/{account}/{region}/{environment}/{component}/terraform.tfstate`.

Each component in each environment has independent state, enabling parallel operations and isolated blast radius.

## SSM Parameter Namespaces

Components publish discovery facts (IDs, ARNs, bucket names — never secrets) to SSM Parameter
Store. Four prefix families coexist, and the prefix records **who reads the parameter**, not
which component wrote it:

| Prefix | Purpose | Writers |
|--------|---------|---------|
| `/platform/<env>/<component>/*` | owner-account metadata and audit — same-account reads by that account's own automation, not a cross-account hand-off | `org-identity`, `org-security`, `org-compliance`, `org-cost`, `org-networking`, `org-scp`, `cost`, `secrets`, `shared-network` |
| `/eks-agent-platform/<cluster-or-env>/<component>/*` | the cluster-consumer contract surface — `cluster-bootstrap` reads these and stamps them onto the ArgoCD cluster registration Secret's annotations, where the `eks-agent-platform` operator and the `eks-gitops` addons consume them, and the `eks-agent-platform` terraform tree resolves them directly as data sources | `managed-monitoring`, `dns`, `cluster-addons`, `agent-iam`/eval-runtime, `observability` |
| `/<env>/<component>/*` | standalone operational components publishing under the bare environment root rather than `/platform/` | `break-glass`, `backup`, `service-quotas` |
| `/aws/*` | AWS-reserved paths the repo names within or reads — CloudWatch log-group names (flow logs, CloudTrail, API Gateway) and the public Ubuntu AMI parameter — following AWS's own conventions, not a landing-zone namespace | (log groups; AMI data lookups) |

The split is intentional for three of the four. `/eks-agent-platform/*` is named for the
**consumer** (the operator's API group / domain) precisely so it forms a stable contract the
cluster reads regardless of which landing-zone component produced the value — decoupling the
producer from the reader is the point. `/platform/*` is the generic owner/org metadata
namespace, read only inside the producing account. `/aws/*` is not ours to name.

The one genuine inconsistency is the bare `/<env>/*` family: those components could sit
under `/platform/<env>/<component>/*` like their siblings. Which ones publish there is
answered by `git grep -n 'aws_ssm_parameter' components/ -A2 | grep 'name.*\${var.environment}'`
rather than listed here, because a list of them is a count that goes stale at the next
component to publish a parameter. It is cosmetic, not a defect — nothing reads them through a hardcoded `/platform/`
path, so the bare prefix breaks nothing; normalizing it is a low-priority cleanup, not a fix.

## Team Ownership

Owning team per component. Most components take their `team` value from the
`_envcommon/aws/` wiring. The exceptions set it as a `variables.tf` default
instead, which is the right shape wherever the owning team is a property of the
component rather than of the environment it is deployed into. Which components
those are is answered by `grep -l 'variable "team"' -A4 components/aws/*/variables.tf
| xargs grep -l default` rather than enumerated here.

| Team | Components |
|------|-----------|
| **platform** | network, cluster, cluster-addons, cluster-bootstrap, dns, private-dns, shared-dns, service-quotas, github-oidc, agent-iam, model-import, bedrock-guardrail, fleet-hub, fleet-vend, fleet-unwedge, portal-hub, portal-spoke, all org-* |
| **sre** | observability, backup |
| **security** | governance, secrets, break-glass |
| **data-platform** | druid, pipeline, tenant-substrate |
| **finops** | cost |
| *(required input)* | managed-monitoring — no `team` default; the caller must supply one |
