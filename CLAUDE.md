# landing-zone

OpenTofu + Terragrunt monorepo for enterprise platform infrastructure on AWS.

## Build & Validate

```bash
task fmt                                              # format all .tf files
task fmt:check                                        # check formatting (CI uses this)
task docs                                             # regenerate every component README's inputs/outputs block
task validate                                         # init + validate every component
task lint                                             # tflint with AWS plugin
task typecheck                                        # mypy over every script under scripts/ (mypy.ini)
task plan ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=network
task apply ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development
```

## Architecture

- **AWS components** under `components/aws/`, grouped by layer:
  - **Network** — `network` (mode-aware VPC: `create` owns a VPC, `adopt` participates in a shared one), `shared-network` (owner side of the cross-account adopt topology, RAM-shares subnets), `egress-network` (central egress hub behind the org transit gateway)
  - **Cluster** — `cluster`, `cluster-bootstrap`, `cluster-addons`
  - **Workload (multi-tenant, `var.tenants`)** — `druid`, `pipeline`, `governance`, `tenant-substrate` (the generic per-tenant datastore substrate: a tenant declares its stateful stores — relational/keyValue/objectStore/queue/cache/stream — and the module provisions them from that declaration, rendered from the Platform CRs by the factory)
  - **Operational** — `observability`, `secrets`, `backup`, `break-glass`, `service-quotas`, `cost`, `dns`, `github-oidc`, `managed-monitoring`
  - **Operational, owner side** — the shared-services/network-account halves of the create/adopt pairs above: `shared-observability` (fleet-wide severity topics), `shared-backup` (the central vault), `shared-dns` (the RAM-shared private zones), `private-dns` (a per-account private zone that resolves against them)
  - **Agent-platform** — `agent-iam` (operator role + tenant permissions boundary + model-artifacts/eval-reports buckets; its `enforce_tenant_tags` holds each role the operator mints to resources carrying its own Platform's `PlatformId` tag), `model-import` (the S3 staging bucket and Bedrock service role a Custom Model Import job reads open-weight files through), `bedrock-guardrail` (the account's one Bedrock guardrail, with content, prompt-attack and PII filters, and its numbered version, published to SSM; agent-iam republishes its id and version for the operator under the cluster's prefix, and agent-iam's `enforce_bedrock_guardrail` holds every tenant model call to it). A tenant's stateful substrate is not a per-app component: it is declared in `Platform.spec.datastores` and provisioned by the generic `tenant-substrate` component; SES / EventBridge Scheduler capabilities are declared in `Platform.spec.identity.capabilities` and the operator generates their grants; for `ses`, tenant-substrate first verifies the Platform's sending domain, `<platform>.<the environment's domain>`, unless the environment's `tenants.selection.yaml` withholds it (`ses_withheld`) or the leaf's `enable_ses_sending` holds sending off; development does both while that account also holds a production site and its mail
  - **Fleet & portal (cross-account, hub-side)** — `fleet-hub`, `fleet-vend`, `fleet-unwedge`, `portal-hub`, `portal-spoke`
  - **Organization (management account)** — `org-identity`, `org-security`, `org-compliance`, `org-cost`, `org-networking`, `org-scp`, `org-backup` (the org-wide backup policy the `BackupPolicy` tag selects against)
- **Shared modules** under `modules/aws/` — `workload-identity` (EKS Pod Identity role factory), `eks-vpc-endpoints` (the private endpoint set both create-mode `network` and `shared-network` build), `vpc-flow-logs` (the flow-log destination and delivery role both VPC-owning components attach), `alert-recipients` (an account's paging URL and alert email, read from SSM and subscribed to the topics a component passes in), `aurora-instances` (the zone each of an Aurora cluster's instances sits in, for `druid` and `tenant-substrate`: each new instance goes to the zone the cluster's instances then occupy least, and an instance the cluster already runs keeps the zone it is in)
- **Environments:** development, staging, production; `hub` (fleet/portal control plane); `org` (management account); `shared` (the shared-services account's own environment)
- **Accounts:** workload-development, workload-staging, workload-production, management (reference wiring here: CI renders it, the owner applies its leaves from a private management repository, `live/aws/management/README.md`, and `scripts/check-management-unapplied.py` fails any workflow that names its tree or an org environment), `fleet` (hub control plane), `network` (network-owner account for the shared-network/egress-network adopt topology), `backup` (the shared backup vault account), `shared-services` (fleet-wide alert topics), `reference-adopt` (the worked adopt-mode consumer wiring — documentation that CI renders, never applied)
- **Installability rule:** nothing a workload leaf parses may reach into another account's directory. A terragrunt cross-account reference resolves at config-parse time, so it fails `init`, not just `apply`, and no `TF_VAR` bypasses it. Enforced by `scripts/check-account-local-deps.py` over two scopes: a leaf under `live/aws/workload-*/` is bounded by its own account directory, and `live/_envcommon/` has no own account — every account includes it, so naming any specific account directory there makes every including leaf reach into it. The check asks whether a path literal resolves into a foreign account rather than which function carried it; each exemption carries its reason in the script's `EXEMPT` table. Cross-account wiring outside `workload-*` is adopt mode, and its worked examples live in `live/aws/reference-adopt/`
- **Teardown rule:** in a component declaring `force_destroy_buckets`, every teardown-gate attribute (`force_destroy`, `skip_final_snapshot`, `final_snapshot_identifier`, `deletion_protection`, `deletion_protection_enabled`, `recovery_window_in_days`) must resolve permissively when the lever is set, and every protectable resource must carry the gate its type needs. AWS spreads these across resources the dependency graph does not join, so a partially-gated component empties its data and then wedges on what it still protects. A component without the lever declares why in the script's `EXEMPT` table. Enforced by `scripts/check-teardown-gates.py`
- **Tenant-schema rule:** every field a `tenants` object type declares must be read by a resource in that component. A field with no reader is a control an operator can set, sees accepted, and believes is in force. Enforced by `scripts/check-tenant-schema-readers.py`
- **Moved-block rule:** a `moved` block stays once a module has made the move. It is the only thing that carries a state across a renamed address. Forks of this template apply on their own schedule, so a state holding the old address can outlive the rename indefinitely, and deleting the block makes that state plan a destroy. No `tofu test` sees the deletion, because each test run keeps its own state for each module source. Every move is recorded in `MOVES` in `scripts/check-moved-blocks.py`, which fails a recorded move without its block and a block not recorded
- **Name-length rule:** every variable that builds an IAM or S3 name carries a `length()` validation where it enters the root, on the variable alone or on the composed name (`length("${var.environment}-druid-${k}-000000000000-deepstorage") <= 63`), so the longest name fits AWS's limit for every value the validations accept: an IAM role name 64 (a `name_prefix` 38), a policy name 128, an S3 bucket name 63. AWS refuses an over-long name at apply, after a plan that showed nothing. A component's validation counts for a root that passes the variable through unchanged, never for a value the caller composes. Enforced by `scripts/check-name-lengths.py`, which follows each name through locals, for-expressions and module calls, and reads the name inputs of the registry modules it lists. A root whose output another root takes as an input (envcommon's `cluster_name = dependency.cluster.outputs.cluster_name`) holds that output within each consumer's validation of it, so the producer refuses at its own plan a name a consumer would refuse at its plan after the producer is built; the same script checks every wired input against its producer's validations
- **Boundary rule:** every IAM role a component creates carries a permissions boundary the component controls: an `aws_iam_role` or `aws_iam_user` resource, every call into a module whose roles read a boundary input (`workload-identity`, `vpc-flow-logs`, a tenant module, a component a `fleet/` root composes), and every role a registry module call switches on. The boundary resolves, through locals and conditionals, to the component's boundary input (`permissions_boundary_arn`, through `local.permissions_boundary`, or a prefixed one such as `cluster_permissions_boundary_arn`) or to a boundary policy the component creates itself (`fleet-hub`, `fleet-vend`, `fleet-unwedge`, `portal-hub`, `portal-spoke`, `break-glass`, `github-oidc`). A role created without one plans, applies and works, so nothing else notices it. Enforced by `scripts/check-role-boundaries.py`, which lists each registry module's roles, and the input that bounds each one, in `REGISTRY_ROLES`
- **Alert-recipient rule:** no alert recipient is written in this public repository. Each account holds its recipients as SSM `String` parameters the owner writes once (`docs/operations.md`, Alert recipients). `/eks-agent-platform/<env>/alerts/pager_url` holds the paging service's HTTPS integration URL, which `paging_endpoint_parameter` subscribes to `observability`'s critical and warning topics (`shared-observability`'s, for the central topics), to `break-glass`'s alert and to `org-security`'s findings. `/eks-agent-platform/<env>/alerts/email` holds the address that `alert_email_parameter` adds to every budget threshold and anomaly subscription in `cost` and `org-cost`, and subscribes to the cost-alerts, backup, quota, break-glass and security topics. Every component reads them through `modules/aws/alert-recipients`. A plan fails while a named parameter is missing, is a `SecureString`, or holds the wrong shape, and `cost` and `org-cost` refuse a threshold or an anomaly monitor with no recipient. Every alerting leaf in `production`, and in the management account's `org`, must name its recipients, enforced by `scripts/check-production-alert-recipients.py`
- **Aurora-reader rule:** production runs one Aurora reader beside each cluster's first instance (`relational_readers` in tenant-substrate, each druid tenant's `rds_readers`), and development and staging run none. A reader lets a failover promote it in about half a minute instead of waiting minutes for Aurora to replace the writer. Enforced by `scripts/check-aurora-readers.py`
- **Region:** us-east-1. The live tree carries one region directory per account; `scripts/check-region-consistency.py` fails any prose naming a region no tree deploys into
- **Dependency chain:** `network → cluster → {cluster-addons, secrets, observability, managed-monitoring, druid, pipeline, governance, tenant-substrate, agent-iam}`, then `cluster-bootstrap` once `cluster-addons`, `dns` and `managed-monitoring` have applied; `private-dns` needs only `network`
- Standalone (no dependencies): `cost`, `dns` (which `cluster-bootstrap` and `tenant-substrate` read), `backup`, `break-glass`, `service-quotas`, `model-import`, `github-oidc`, `bedrock-guardrail` (which `agent-iam` reads)
- **Deploy-order rule:** `docs/operations.md`'s deployment order applies each component after every component its workload leaves depend on, in any environment, and each entry names exactly those components or says it is standalone; `docs/first-deploy-aws.md` applies each component after what it depends on. A leaf planned before its dependency has applied fails, and both documents had drifted into exactly that. Enforced by `scripts/check-deploy-order.py`, whose `EXEMPT` table carries why `github-oidc`, `ecr-public-pull` and `fleet-hub` sit outside the order
- `shared-network` and `egress-network` run in the network-owner account; `managed-monitoring`, `fleet-hub`, and the portal/fleet roles run on the hub; `org-*` components deploy to the management account only, from that private repository
- **GitOps boundary:** OpenTofu deploys cloud resources + Cilium + ArgoCD. ArgoCD manages in-cluster workloads via [eks-gitops](https://github.com/nanohype/eks-gitops)

## Conventions

- OpenTofu >= 1.11.0, not Terraform — use `tofu` CLI, never `terraform`
- All HCL files: `tofu fmt` style (2-space indent, aligned `=`)
- Component variables must have descriptions (enforced by tflint `terraform_documented_variables`)
- Component outputs must have descriptions (enforced by tflint `terraform_documented_outputs`)
- Every component's `README.md` carries its inputs and outputs between the `BEGIN_TF_DOCS` and `END_TF_DOCS` markers, rendered by terraform-docs (`.terraform-docs.yml`, `scripts/component-docs.sh`). Run `task docs` after changing a variable or an output; `task docs:check` and CI's `component-docs` job fail on a missing README or a stale block. The script runs only the terraform-docs version ci.yml installs, because releases can render a block differently
- Snake_case for all resource names and variables (enforced by tflint `terraform_naming_convention`)
- Default tags (Environment, ManagedBy, Project) are injected by the root config (`live/root.hcl`) — do not duplicate in components
- Every component lives in `components/aws/{name}/` with its own `versions.tf`
- Dependency wiring lives in `live/_envcommon/aws/{name}.hcl`, not in the component itself
- The interface inputs are wired by name from two places, and they are not uniform. `live/root.hcl` passes `region` and `environment` to every leaf: every component declares `environment`, and every component but `portal-hub` and `portal-spoke` declares `region`. Envcommon wires `vpc_id`, `cluster_sg_id` and `cluster_name` from dependency outputs where a component declares them: `vpc_id` in `cluster`, `cluster-bootstrap`, `private-dns` and `tenant-substrate`; `cluster_sg_id` in `druid`, `governance`, `pipeline` and `tenant-substrate`; `cluster_name` in `agent-iam`, `cluster-addons`, `cluster-bootstrap`, `druid`, `governance`, `managed-monitoring`, `observability`, `pipeline`, `secrets` and `tenant-substrate`. `cluster` declares `cluster_name` as well, as the base name of the cluster it creates (default `platform`). A component that declares an interface input it doesn't consume tags it with an inline `# tflint-ignore: terraform_unused_declarations` + rationale. A required input that nothing supplies makes the component unplannable in every environment, and the `Every leaf has all its required inputs` CI step catches that without credentials. Any *other* unused variable/local/data source is dead code — remove it, don't suppress it (`task lint` gates this at `notice`)
- Environment-specific overrides go in `live/aws/{account}/{region}/{env}/{component}/terragrunt.hcl`
- A dependency with `mock_outputs` admits them to `plan` only through `mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? [...] : [...]`, the second list without `plan`. deploy.yml saves its plan with `MOCK_OUTPUTS_IN_PLAN=false`, so the plan it applies reads only real outputs. Enforced by `scripts/check-plan-mocks.py`
- State path: `s3://{account_id}-{region}-tfstate/{env}/aws/{account}/{region}/{env}/{component}/terraform.tfstate`: the leaf's environment, then its path under `live/` (native S3 locking; the lock is the same key with `.tflock` appended). `scripts/check-state-key-docs.py` holds every documented key to that shape, and CI's evaluate job checks that every leaf renders it

## Multi-Tenant Pattern

The multi-tenant components use `var.tenants = map(object({...}))` with `for_each`:
druid, pipeline, governance, tenant-substrate.

Each tenant gets isolated AWS resources (databases, buckets, queues, Pod Identity roles).
Tenant modules live in `components/aws/{name}/modules/tenant/`.

## File Structure

```
components/
  aws/                     # AWS OpenTofu root modules
    {name}/
      main.tf
      variables.tf
      outputs.tf
      versions.tf
      README.md            # prose, plus the generated inputs/outputs block
      modules/tenant/      # sub-module for multi-tenant components
modules/
  aws/
    workload-identity/     # EKS Pod Identity role factory
    eks-vpc-endpoints/     # private endpoint set (create-mode network + shared-network)
live/
  root.hcl                 # root config (AWS provider + S3 state backend)
  _envcommon/
    aws/{name}.hcl         # dependency wiring + shared inputs
  aws/
    cloud.hcl              # anchor for component source resolution
    {account}/
      account.hcl          # account_id, account_alias
      {region}/
        region.hcl         # region
        {env}/
          env.hcl          # environment, cost_center, business_unit, etc.
          {component}/terragrunt.hcl
```

## Testing Changes

1. `task check` — the whole pre-push sequence, listed below with what only CI runs
2. `task plan ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=<name>` — dry-run against development

`task check` runs CI's formatting (`tofu fmt` and `terragrunt hcl format`), the component READMEs' generated blocks (it needs terraform-docs, at the version ci.yml installs), validation, lint, the scripts' type check (it needs mypy, types-PyYAML and coverage.py, at the versions ci.yml installs), `tofu test` suites, gates and their self-tests, the gates' coverage floor (it needs coverage.py), and the credential-less render of every leaf. CI also runs what it does not: checkov and zizmor, the locked providers' vulnerability scan (`task provider-vulns` runs it, given govulncheck and the network), the check that each vendored file is its source at its recorded commit (`task vendored-sources`, given the network), the required-inputs check (`terragrunt hcl validate --inputs`), the PR plan, which needs the plan role, and the tenant re-render, which needs the Platform CRs from other repositories. The individual steps (`fmt:check`, `docs:check`, `validate`, `lint`, `typecheck`, `test`, `gates`, `coverage`, `evaluate`) stay available for a faster loop on one of them.

## CI/CD

- `ci.yml` — PRs: placeholders gate, fmt, the component READMEs' generated blocks, validate (per-component matrix), tofu test, tflint, checkov, the locked providers' vulnerability scan, each vendored file held to its source at its recorded commit (eks-gitops' Falco contracts, copied under `contracts/`), terragrunt evaluate (live-leaf render), mock-outputs cross-check, smoke-outputs cross-check, plan matrix (`workload-development` leaves only — the one account its plan role reaches)
- `deploy.yml` — manual dispatch: account/region/environment/component, plan or apply. A `plan` job saves the plan and shows it in the job summary; for an apply, an `apply` job in the same environment applies exactly that file, so production approves before the plan and again before the apply. An apply takes one component; `component=all` only plans
- `destroy.yml` — manual dispatch: development/staging only, requires confirmation string. A development destroy that takes the cluster down then deletes the EBS volumes and snapshots its CSI driver created (`scripts/reap-cluster-volumes.py`)
- `drift.yml` — scheduled weekday drift detection on production + staging (matrix auto-discovered), creates GitHub issues; turned off in the repository's Actions settings until the first account's plan role is recorded (`docs/operations.md`, arming drift detection)
- `vendored-sources.yml` — scheduled weekdays and manual dispatch, not a required check: fails once a vendored file's source has moved on past the commit `scripts/vendored.json` records, so a contract edited in eks-gitops shows here without failing merges
- `e2e.yml` — manual dispatch: provisions a real substrate, installs the operator, deploys a tenant via GitOps, then tears down (never scheduled — real spend)
- Auth: AWS OIDC. Every account id and role ARN a workflow reads is a secret on the environment its job declares, refused at repository and organization level by a no-environment `refuse-inherited-config` job, reaching a step only whole, and masked by `scripts/mask-aws-ids.sh` before anything prints (enforced by `scripts/check-workflow-id-masking.py`). ci.yml's plan job reads `AWS_ROLE_ARN` and `TERRAGRUNT_ACCOUNT_ID` from the `plan` environment, drift.yml `DRIFT_PLAN_ROLE_ARNS` (one plan role per account directory) from the main-only `drift` environment, deploy.yml and destroy.yml `DEPLOY_ROLE_ARN` and `DEPLOY_ACCOUNT_ID` from their GitHub Environment, e2e.yml `E2E_AWS_ROLE_ARN` from `e2e`
- **Domains:** no environment's domain is written in this repository. The `dns` and `private-dns` leaves read `DNS_DOMAIN`, and both components refuse an empty domain at plan, so a run that leaves it unset fails there. deploy.yml, destroy.yml and ci.yml's plan job pass the `DNS_DOMAIN` variable of their GitHub Environment, which `refuse-inherited-config` refuses at repository and organization level. drift.yml passes the `drift` environment's `DRIFT_DNS_DOMAINS` map from environment to domain, and a local run passes the shell's (`docs/operations.md`, Domains). Neither variable can carry an id, and `scripts/workflow-id-masking.toml` allows both in the jobs that hold AWS credentials
- **Id naming rule:** a secret, variable or input that carries an AWS account id, a role ARN or the state bucket is named with `ROLE_ARN`, `ARN`, `ACCOUNT_ID`, `ACCOUNT_NUMBER`, `AWS_ACCOUNT`, `STATE_BUCKET` or `TFSTATE` among its words. The id-masking gate recognises ids by that name and by the keys they feed, so a name outside the rule is a review-time violation, not a pass
