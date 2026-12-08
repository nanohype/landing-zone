# Inputs Catalog

Every value an operator must supply to stand up an environment, and where it
lives. Terragrunt resolves inputs bottom-up: `account.hcl` → `region.hcl` →
`env.hcl` → each component's `_envcommon/*.hcl`. `root.hcl` reads the first three
and injects `region` + `environment` into every component plus the org-wide
`default_tags`.

There is no `.env` file — these are HCL `locals`, tracked in git except where a
placeholder + env-var override keeps a real value out of the tree (account id).

## Per-account — `live/aws/<account>/.../account.hcl`

| Local | Example | Notes |
|-------|---------|-------|
| `account_id` | `"111122223333"` | The tracked file holds a **placeholder**. CI/automation injects the real id via the `TERRAGRUNT_ACCOUNT_ID` env var (`root.hcl` falls back to `account.hcl` for local deploys). A real account id must never land in a tracked file. |

## Per-region — `live/aws/.../region.hcl`

| Local | Example | Notes |
|-------|---------|-------|
| `region` | `"us-east-1"` | Declared (no default) by every component; passed down from `root.hcl`. |

## Per-environment — `live/aws/.../<env>/env.hcl`

These populate the org-wide `default_tags` (rendered as AWS PascalCase per the
resource-tagging standard) and are the identity every resource inherits.

| Local | Required? | Example | Renders as tag |
|-------|-----------|---------|----------------|
| `environment` | yes | `"development"` | `Environment` |
| `cost_center` | yes | `"platform-engineering"` | `CostCenter` |
| `business_unit` | yes | `"engineering"` | `BusinessUnit` |
| `data_classification` | yes | `"internal"` | `DataClassification` |
| `compliance` | yes | `"soc2"` | `Compliance` |
| `repository` | yes | `"nanohype/landing-zone"` | `Repository` |
| `owner` | optional | `"platform-engineering"` | `Owner` (falls back to `cost_center`) |

`environment` must match `^[a-z][a-z0-9-]*$` (enforced by variable validation in
every component). `github-oidc` narrows it to `development`, `staging`,
`production`, `hub`, `org` or `shared`, because its plan-role trust rules are
keyed on those names and reads every `env.hcl` in the account to apply them: a
new environment name needs those rules extended before a `github-oidc` leaf can
sit in its account.

Route 53 hosted zones are the one exception to "every resource inherits". Route 53's
`ChangeTagsForResource` accepts at most 10 tags per call, and the default tag set alone is
11, so `dns`, `private-dns` and `shared-dns` create their zones through a `route53` provider
without `default_tags` and tag them with an allowlisted subset (`Environment`, `ManagedBy`,
`Project`, `CostCenter`, `BusinessUnit`, `DataClassification`, `Owner`) plus `Component`,
`Team` and `Name`. `Compliance`, `Repository`, `Revision` and `Lifecycle` are not on hosted
zones. See each component's `route53-tags.tf`.

## Injected by CI — environment variables

| Var | Purpose |
|-----|---------|
| `TERRAGRUNT_ACCOUNT_ID` | real AWS account id (overrides the `account.hcl` placeholder) |
| `GITHUB_SHA` | short commit → the `Revision` tag; `"local"` off-CI |
| `AWS_ROLE_ARN` | the read-only OIDC plan role (`github-oidc`'s `plan_role_arn`, not `deploy_role_arn`) that ci.yml's plan job assumes from `environment: plan` (a secret on the `plan` environment, beside `TERRAGRUNT_ACCOUNT_ID`; either unset ⇒ PR Plan jobs skip green; either still a variable ⇒ they fail) |
| `DRIFT_PLAN_ROLE_ARNS` | drift.yml only: a single-line JSON object mapping each account directory to the plan role (`plan_role_arn`) in that account; each drift leaf assumes its account's role and passes the ARN's account id as `TERRAGRUNT_ACCOUNT_ID`. A **secret on the `drift` GitHub Environment** (main-only branch policy, no reviewers) and nowhere else: a repository- or organization-level secret or variable of that name fails the run (`refuse-inherited-config`). Every account id and role ARN in it is masked in the job logs and redacted from drift issues. Unset ⇒ every drift.yml run fails at `select-accounts`, so the workflow stays turned off until the first entry exists; an account directory with no entry is skipped and listed in the run summary; see [operations.md](operations.md#driftyml----drift-detection) and its per-account bring-up list |

`deploy.yml` and `destroy.yml` do not read the `plan` environment's `AWS_ROLE_ARN` and
`TERRAGRUNT_ACCOUNT_ID`. They read the `DEPLOY_ROLE_ARN` and `DEPLOY_ACCOUNT_ID` secrets from the GitHub Environment they declare (`development`, `staging`,
`production`) and pass the id to terragrunt as `TERRAGRUNT_ACCOUNT_ID`, so each environment
names its own `workload-<environment>` account. A secret an environment does not set
inherits the repository's (then the organization's) value, so the names differ from the
plan-role pair on purpose, and both workflows refuse to run while either `DEPLOY_*`
name is set at repository or organization level, or as a variable anywhere. Every
account id and role ARN a workflow reads is a secret, masked before anything prints (see
[operations.md](operations.md#account-ids-in-the-actions-logs)). Both jobs fail when the environment leaves
either one unset rather than falling back to the `account.hcl` placeholder, and fail when
the assumed credential's account is not `DEPLOY_ACCOUNT_ID` (see
[operations.md](operations.md#deployyml----manual-deploy)).

## Input precedence

**An ambient `TF_VAR_*` environment variable beats a leaf's `inputs` value for the same
variable.** This is the opposite of the natural assumption, and it is load-bearing in two
directions, so it is worth stating plainly.

The mechanism: terragrunt passes `inputs` to tofu *through* the environment, setting each
entry as `TF_VAR_<name>`. It does not overwrite a variable already set in the parent process.
Terragrunt documents the resulting order, highest priority first:

1. explicitly set `TF_VAR_*` environment variables
2. `inputs` set in `terragrunt.hcl` (including everything merged in from `_envcommon`)
3. variable defaults in the component

So it is a vendor contract, not a quirk of one version.

### Consequence 1 — an injected `TF_VAR` silently overrides a deliberate leaf value

Anything that exports `TF_VAR_*` onto the terragrunt runner — CI, a day-0 installer, a
shell — wins over what the committed leaf carefully set for that environment. Injecting a
value unconditionally is therefore not a no-op when the tree already has an opinion; it
replaces that opinion silently, with no plan diff to review and nothing in the leaf to
suggest it happened.

The practical rule for anything that injects: inject a value only when it differs from the
default, so that "unset" and "set to the default" stay distinguishable. Otherwise a knob
that looks inert quietly overrides per-environment tuning.

`TERRAGRUNT_ACCOUNT_ID` above is the sanctioned instance of this pattern — the leaf carries a
placeholder precisely so the environment can win.

### Consequence 2 — no `TF_VAR` can rescue an unapplied `dependency`

A `dependency` block is evaluated while terragrunt *parses* the unit's config, before any
tofu process exists — and `TF_VAR_*` only ever reaches that process. So an unresolvable
dependency output fails `terragrunt init` just as hard as `apply`, and there is no
environment variable that gets past it.

That is why a leaf under `live/aws/workload-*/` may not depend on a unit outside its own
account directory: such a leaf cannot be brought up at all, regardless of what a caller
supplies. `scripts/check-account-local-deps.py` enforces it; cross-account worked examples
live in `live/aws/reference-adopt/`.

## Component-specific — `live/_envcommon/aws/<component>.hcl`

Beyond the common inputs, each component declares its own. Every input a component
accepts, with its type, default and description, is in the generated block of its
README (`components/aws/<component>/README.md`, rendered by `task docs`). The ones an
operator most often sets:

| Input | Component(s) | Notes |
|-------|--------------|-------|
| `team` | all | owning team → `Team` tag (e.g. `platform`, `data-platform`, `sre`) |
| `cluster_name` | [`cluster`](../components/aws/cluster/README.md#inputs-and-outputs), addons | base name, prefixed with `environment` |
| `cluster_version` | [`cluster`](../components/aws/cluster/README.md#inputs-and-outputs) | Kubernetes `major.minor`, e.g. `"1.36"` (regex-validated) |
| `eks_addon_versions` | [`cluster`](../components/aws/cluster/README.md#inputs-and-outputs) | pinned addon versions; re-pin when `cluster_version` moves |
| `cluster_endpoint_public_access` + `..._cidrs` | [`cluster`](../components/aws/cluster/README.md#inputs-and-outputs) | **not set in the committed tree** — private by default; posture is supplied by rackctl at apply time (see [EKS API endpoint posture](#eks-api-endpoint-posture)) |
| `gitops_repo_url` | [`cluster-bootstrap`](../components/aws/cluster-bootstrap/README.md#inputs-and-outputs) | **not set in the committed tree, and required with no default** — the app-of-apps must point at this org's own fork, so the component fails the plan rather than guess. Every caller supplies it; `scripts/e2e.sh` passes `https://github.com/nanohype/eks-gitops` unless `E2E_GITOPS_REPO_URL` overrides |
| `tenants` | [`druid`](../components/aws/druid/README.md#inputs-and-outputs), [`pipeline`](../components/aws/pipeline/README.md#inputs-and-outputs), [`governance`](../components/aws/governance/README.md#inputs-and-outputs), [`tenant-substrate`](../components/aws/tenant-substrate/README.md#inputs-and-outputs) | per-tenant maps. `druid`, `pipeline` and `governance` mint a tenant's Pod Identity roles, one per workload; `tenant-substrate` mints none, and its map is rendered from the Platform CRs, not hand-authored |
| `relational_readers` | [`tenant-substrate`](../components/aws/tenant-substrate/README.md#inputs-and-outputs) | Aurora replicas each relational datastore runs beside its first instance where its Platform CR sets no `readers` of its own, 0 to 15. A Platform CR carries no environment, so this is how the same CR runs a reader in production (`1`) and none in development or staging (the default `0`). Each new instance goes to the zone the cluster's instances then occupy least, so a reader sits in another zone than the writer while there are zones to spare, and a failover promotes it in about half a minute instead of waiting minutes for Aurora to replace the instance. `druid` takes the same count per tenant as `rds_readers` |
| `cluster_iam_role_path` + `cluster_permissions_boundary_arn` | [`cluster`](../components/aws/cluster/README.md#inputs-and-outputs) | set for cross-account fleet-vend gating; defaults `/` + empty = same-account |
| `network_mode` + `adopt_*` | [`network`](../components/aws/network/README.md#inputs-and-outputs) | whether the VPC is built here or adopted from a shared owner (see [Network mode](#network-mode-create--adopt)) |
| `observability_tier` | [`cluster-bootstrap`](../components/aws/cluster-bootstrap/README.md#inputs-and-outputs) | `floor` (the gateway exports to CloudWatch and X-Ray) or `full` (to AMP, Loki and Tempo, with AMG) — published as the `observability/tier` cluster-Secret label the eks-gitops generators select on (see [Observability tier](#observability-tier-floor--full)) |

## Observability tier (floor | full)

Every cluster runs one of two observability substrates, set per environment as
`observability_tier` in its `env.hcl` and published as the `observability/tier` label on the
ArgoCD cluster registration Secret. Envcommon passes the one value to both `cluster-bootstrap`
and `observability`, so the substrate a cluster runs and the alarms it gets cannot disagree: on
`floor`, `observability` pages on Falco detections that no Grafana rule evaluates, wherever its
`enable_cluster_alarms` is on. An environment whose `env.hcl` sets none passes nothing, and
both components take `floor`. The hub's `cluster-bootstrap` leaf pins its own.

| | `floor` | `full` |
|---|---|---|
| metrics | CloudWatch — Container Insights from the `amazon-cloudwatch-observability` addon, plus application metrics as CloudWatch EMF | Container Insights from the addon, plus application metrics in Amazon Managed Prometheus |
| logs | CloudWatch Logs | Loki |
| traces | AWS X-Ray | Tempo |
| dashboards | the CloudWatch dashboard this account already builds | that, plus Amazon Managed Grafana |

Both tiers run the OpenTelemetry node agent and a gateway serving the same
`telemetry.monitoring.svc:4317/4318` endpoint, so **a tenant chart is byte-identical across
tiers** — only the gateway's exporters differ. A full-tier gateway writes no EMF and no
CloudWatch Logs. The Container Insights addon is installed at both tiers, because the
CloudWatch alarms and dashboard this component builds are not tier-specific, and its
`containerLogs` is off at both, so a cluster's logs reach CloudWatch only through the floor
gateway. What else the tier gates is the in-cluster stack on top.

The label is always set, never omitted. An ApplicationSet generator selects on a value and
cannot branch on a key's absence, so a conditional label would make every full-tier generator
silently match nothing.

The default is `floor` — a vended cluster is born light and opting up is deliberate. Every
cluster in the committed tree pins `full` explicitly rather than relying on the default, so
no existing cluster can lose telemetry to a change in what the default means.

## Network mode (create | adopt)

The `network` component runs in one of two modes, set per leaf via `network_mode`. Both modes
expose the identical output interface, so the paired `cluster` leaf wires against one contract
either way (it derives `stamp_subnet_tags` from the `network_mode` output — `create` stamps its
own subnet tags, `adopt` defers to the VPC owner).

| Input | Mode | Default | Meaning |
|-------|------|---------|---------|
| `network_mode` | both | `"create"` | `"create"` builds a VPC here; `"adopt"` participates in one owned elsewhere |
| `vpc_cidr` | create | `10.0.0.0/16` | literal CIDR; mutually exclusive with `ipam_pool_id` |
| `ipam_pool_id` | create | `""` | draw the VPC CIDR from an IPAM pool (the org env sub-pool, RAM-shared in) instead of a literal |
| `ipam_netmask_length` | create | `0` | required 16–20 with a pool; subnets carve 8 bits smaller (min /28) |
| `transit_gateway_id` | create | `""` | attach to the org TGW (requires an IPAM CIDR — a literal `/16` can overlap another attached VPC) |
| `centralized_egress` | create | `false` | route egress via the TGW to `egress-network` instead of local NAT (requires a TGW) |
| `availability_zone_ids` | create | `[]` | opt-in zone-ID allowlist; set, the first `max_azs` IDs are the subnet zones (the same physical zones in every account); empty, the first `max_azs` zones by name |
| `nat_gateways` | create | `1` | `1` (shared) or `max_azs` (per-AZ HA); an in-between value is rejected |
| `enable_flow_logs` | create | `false` | set explicitly at each leaf (staging/production on) |
| `enable_eks_interface_endpoint` | create | `true` | set `false` for an eks-fleet provisioning hub (its private DNS shadows the OIDC issuer) |
| `adopt_vpc_id` | adopt | `""` | **required** — the VPC to participate in |
| `adopt_private_subnet_ids` | adopt | `[]` | **required non-empty** — private subnets in the adopted VPC |
| `adopt_public_subnet_ids` | adopt | `[]` | optional (empty = private-only cluster) |

A field from the wrong side (a create-mode lever under `adopt`, or an `adopt_*` input under
`create`) is a contradiction and is rejected at variable validation, not silently ignored. In
`adopt` mode a consumer-side preflight asserts at plan — not at cluster-Ready — that every
adopted subnet is in the VPC and has a live default-egress route. The S3 gateway route is the
owner's to assert: the provider's route-table data source omits VPC endpoint routes, so a
participant cannot observe it. The owner side of that contract is documented in
`components/aws/shared-network/README.md`; the mode itself in `components/aws/network/README.md`.

## EKS API endpoint posture

Two `cluster` inputs decide whether the EKS API server is reachable from the public
internet:

| Input | Type | Default | Meaning |
|-------|------|---------|---------|
| `cluster_endpoint_public_access` | `bool` | `false` | `true` exposes a public API endpoint; `false` keeps it private (VPC-only, reached via bastion/VPN) |
| `cluster_endpoint_public_access_cidrs` | `list(string)` | `[]` | allow-list for the public endpoint. **Required (non-empty) whenever public access is on** — the component fails closed at plan time; there is no `0.0.0.0/0` fallback |

**The committed tree does not set either one.** Every `live/.../cluster/terragrunt.hcl`
leaf inherits the component's own `false` default, so it is private-by-default and plans
clean with zero external input — a plan from a fresh checkout never opens the control
plane and never trips the fail-closed CIDR validation.

Posture is a fragile, per-run choice, so it is owned by
[rackctl](https://github.com/rackctl/rackctl), not committed. rackctl's `cluster` phase
reads `cluster.endpointPublicAccess` and `cluster.endpointAllowlist` from `rackctl.yaml`
and exports them onto the terragrunt runner as two `TF_VAR`s that layer over the generic
committed tree (see [Input precedence](#input-precedence) — an ambient `TF_VAR` wins, which
is what makes this seam work, and what makes unconditional injection of any *other* knob
dangerous):

| `TF_VAR` | Carries | Shape |
|----------|---------|-------|
| `TF_VAR_cluster_endpoint_public_access` | the bool | `true` / `false` |
| `TF_VAR_cluster_endpoint_public_access_cidrs` | the allow-list | JSON array, e.g. `["203.0.113.4/32"]` |

When public access is requested with an empty allow-list, rackctl auto-detects the
operator's public egress IP and scopes the endpoint to `<ip>/32` rather than opening it
to the world — a public endpoint is never provisioned without an allow-list.

To reproduce the rackctl-supplied path on a manual `task` deploy (terragrunt forwards
`TF_VAR_*` to tofu), export the pair before applying `cluster`:

```bash
export TF_VAR_cluster_endpoint_public_access=true
export TF_VAR_cluster_endpoint_public_access_cidrs="[\"$(curl -s https://checkip.amazonaws.com)/32\"]"
task plan ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=cluster
```

Leave them unset for a private endpoint.

## Bringing up a new environment — checklist

1. Create `account.hcl` (placeholder id), `region.hcl`, `env.hcl` under a new
   `live/aws/<account>/<region>/<env>/` path.
2. Fill the six required `env.hcl` locals above.
3. Set `AWS_ROLE_ARN` and `TERRAGRUNT_ACCOUNT_ID` (secrets on the `plan` environment) and the OIDC trust for the new repo/env.
   For a `staging` or `production` env in a new account directory, add that
   directory and the account's `github-oidc` plan role to the
   `DRIFT_PLAN_ROLE_ARNS` secret on the `drift` GitHub Environment once the
   directory's leaves are on the default branch and have been applied. Until
   then drift.yml skips its leaves; a key added before they are on the default
   branch names no planned account, and the run ends red, and one added before
   they are applied files a drift issue for every leaf that plans as creates.
   The account's plan role comes from its own `github-oidc` leaf, with
   `plan_allowed_subject_claims = ["environment:drift"]` and
   `github_repos = ["landing-zone"]`, applied locally with that account's
   credentials. The component refuses any other trust in an account holding
   `staging` or `production`, whichever environment directory the leaf sits in:
   `live/_envcommon/aws/github-oidc.hcl` passes it every environment the account
   holds (`account_environments`, read from the account's `env.hcl` files), so a
   new `env.hcl` changes what the account's existing `github-oidc` leaf must
   trust. Adding a `staging` or `production` directory to the development-only
   account would refuse its `environment:plan` plan role until it moves to
   `environment:drift`. An account holding only `hub`, `org` or `shared` takes
   `create_plan_role = false`. Do this after the setup in
   [operations.md](operations.md#required-before-any-staging-or-production-plan-role).
4. `terragrunt run --all -- plan` from the env dir; deploy components in dependency
   order (see [architecture.md](architecture.md) Dependency Graph).
