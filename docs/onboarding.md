# Onboarding Guide

Welcome to landing-zone. This guide gets you from zero to your first `plan` output.

## What This Repo Does

This repo provisions and manages the platform's AWS infrastructure: networking, EKS clusters, databases, queues, storage, IAM, monitoring, and cost controls. It uses OpenTofu for resource definitions and Terragrunt for environment orchestration.

**What it does NOT do:** in-cluster workloads (Kubernetes deployments, Helm releases beyond bootstrap). Those are managed by ArgoCD via the [eks-gitops](https://github.com/nanohype/eks-gitops) repo.

## Tool Installation

| Tool | Version | Install |
|------|---------|---------|
| [OpenTofu](https://opentofu.org/docs/intro/install/) | >= 1.11.0 | `brew install opentofu` |
| [Terragrunt](https://terragrunt.gruntwork.io/docs/getting-started/install/) | latest | `brew install terragrunt` |
| [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | v2 | `brew install awscli` |
| [TFLint](https://github.com/terraform-linters/tflint) | latest | `brew install tflint` |
| TFLint AWS plugin | the version `.tflint-aws.hcl` pins | `tflint --init -c .tflint-aws.hcl` |
| [Python](https://www.python.org/downloads/) | >= 3.11 | `brew install python` |
| [coverage.py](https://coverage.readthedocs.io/) | the version `ci.yml` installs | `pip install coverage==<that version>` |
| [terraform-docs](https://terraform-docs.io/) | the version `ci.yml` installs | `go install github.com/terraform-docs/terraform-docs@<that version>` |

## Cloud Access

Access is managed through AWS IAM Identity Center (SSO), configured by the `org-identity` component.

1. Get your SSO start URL and permission set from a platform engineer
2. Configure a profile:
   ```bash
   aws configure sso
   ```
3. Login:
   ```bash
   aws sso login --profile <your-profile>
   ```
4. Verify:
   ```bash
   aws sts get-caller-identity --profile <your-profile>
   ```

Set the profile as default or export `AWS_PROFILE` for Terragrunt to pick up.

CI uses GitHub OIDC federation -- no long-lived credentials.

## Verify Setup

Run the local validation suite -- no cloud credentials needed:

```bash
task check
```

It runs formatting, the component READMEs' generated blocks, validation, lint, the `tofu test` suites, every gate under `scripts/` with its self-test, the gates' coverage floor, and the credential-less render of every leaf. CI runs all of it, and also checkov and zizmor, the locked providers' vulnerability scan, the required-inputs check, the PR plan and the tenant re-render. If `tflint` fails, make sure you ran `tflint --init -c .tflint-aws.hcl` to install the plugin.

## Your First Plan

```bash
task plan ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=network
```

This runs `terragrunt plan` for the network component in development. You need valid AWS credentials for this step.

## Codebase Walkthrough

### `components/`

OpenTofu root modules under `components/aws/`. Each is self-contained with `main.tf`, `variables.tf`, `outputs.tf`, and `versions.tf`. A multi-tenant component — one taking a `tenants` map and using `for_each` — also has a `components/aws/<name>/modules/tenant/` sub-module holding the per-tenant resources. The path is written in full because `modules/` is also a top-level directory in this repo, holding the shared modules components compose — a different thing entirely.

Components define **what** to create. They are environment-agnostic -- no hardcoded account IDs, regions, or environment names.

### `live/`

Terragrunt configuration that wires components to environments.

- **`root.hcl`** (root) -- generates the AWS provider with default tags and configures the S3 state backend. Every environment inherits this.
- **`_envcommon/aws/{name}.hcl`** -- one per component. Declares dependencies (which other components' outputs this one needs) and shared inputs.
- **`aws/{account}/{region}/{env}/env.hcl`** -- environment-specific locals (identifiers, cost center, business unit, data classification, compliance, repository).
- **`aws/{account}/{region}/{env}/{component}/terragrunt.hcl`** -- per-environment overrides (e.g., node counts, feature toggles, tenant maps).

### `modules/`

Shared sub-modules used across components:

- **`aws/workload-identity/`** -- EKS Pod Identity role factory. Creates an IAM role trusted by `pods.eks.amazonaws.com` (no OIDC provider) and binds it to a specific Kubernetes namespace and service account through an EKS Pod Identity association.
- **`aws/eks-vpc-endpoints/`** -- the private interface-endpoint set both create-mode `network` and `shared-network` build, so a cluster with no public egress can still reach the AWS APIs it needs.
- **`aws/vpc-flow-logs/`** -- the flow-log destination and its delivery role, attached by whichever component owns the VPC.
- **`aws/alert-recipients/`** -- an account's paging URL and alert email, read from the SSM parameters the owner writes and subscribed to the alert topics a component passes in (see `docs/operations.md`, Alert recipients).
- **`aws/aurora-instances/`** -- the zone each of an Aurora cluster's instances sits in, for `druid` and `tenant-substrate`. A reader goes to the zone the cluster's other instances occupy least, so it survives the loss of the writer's zone. An instance the cluster already runs keeps the zone it is in, read from AWS at plan: a changed zone forces a replacement, which AWS refuses under the same name.

### Key Files

- **`Taskfile.yaml`** -- task automation (`fmt`, `validate`, `lint`, `plan`, `apply`)
- **`.tflint-aws.hcl`** -- TFLint configuration with the AWS plugin
- **`.terraform-docs.yml`** -- how terraform-docs renders the inputs and outputs block in each component's README (`task docs`)
- **`scripts/init-backend-aws.sh`** -- creates the S3 state backend

## Key Concepts

### Workload Identity (EKS Pod Identity)

Pods assume IAM roles via EKS Pod Identity — the EKS control plane injects credentials for the pod's service account, with no OIDC provider or role-arn annotation involved. The `modules/aws/workload-identity/` module scopes each role to a specific namespace and service account.

### Multi-Tenant Pattern

Four components accept a `var.tenants` map and mint per-tenant resources via `for_each`:
`druid`, `pipeline`, `governance`, and `tenant-substrate`. The first three are
purpose-built — a tenant's Druid cluster, its pipeline, its governance guardrails —
and their tenant maps are hand-authored. `tenant-substrate` is the generic one and the
default path for a new Platform tenant: declare the stores on the Platform CR and its
`var.tenants` is rendered from those declarations rather than written by hand.
Tenants are isolated at the resource level (separate databases, buckets, queues, caches with AUTH,
IAM roles).

### GitOps Boundary

OpenTofu manages cloud resources plus the initial bootstrap of Cilium (CNI) and ArgoCD (via `cluster-bootstrap`). Once ArgoCD is running, it takes over all in-cluster workload management from the `eks-gitops` repo.

### Default Tags

The root `root.hcl` injects metadata on every resource via the provider's `default_tags`. Components must not duplicate these.

### State Management

State lives in S3 with native conditional-write locking (`use_lockfile`). Buckets are named `{account_id}-{region}-tfstate`, versioned, and encrypted. Each component in each environment has its own state file.

## Next Steps

- [First-time AWS Deploy](first-deploy-aws.md) -- account setup → running cluster (IAM Identity Center, EKS, AMP/AMG)
- [Architecture](architecture.md) -- design rationale, dependency graph, security model
- [Operations](operations.md) -- day-to-day procedures, CI/CD details
- [Runbooks](runbooks.md) -- incident procedures (drift, state locks, break-glass)
- [Troubleshooting](troubleshooting.md) -- common errors and fixes
