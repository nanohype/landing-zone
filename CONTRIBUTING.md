# Contributing

Guide for developing and extending the landing-zone infrastructure.

## Prerequisites

Complete the [Onboarding Guide](docs/onboarding.md) first -- tool installation, cloud access, and codebase orientation.

## Development Workflow

1. **Branch** -- create a feature branch from `main`
2. **Validate locally** -- `task check` (formatting, the component READMEs' generated blocks, validation, lint, the `tofu test` suites, every gate under `scripts/` with its self-test, the gates' coverage floor, and the credential-less render of every leaf)
3. **Plan against development** -- `task plan ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=<name>`
4. **Open a PR** -- CI runs fmt, validate (per-component matrix), tflint, checkov, and the plan matrix (`workload-development` leaves only)
5. **Review** -- get approval, verify plan output in CI
6. **Merge** -- deploy via `deploy.yml` workflow dispatch

## Adding a New Component

1. Create `components/aws/{name}/` with these files:
   - `main.tf` -- primary resources
   - `variables.tf` -- inputs (all must have `description`, enforced by tflint). A variable that builds an IAM or S3 name carries a `length()` validation, on itself or on the composed name, so the longest name fits AWS's limit (`scripts/check-name-lengths.py`)
   - `outputs.tf` -- outputs (all must have `description`, enforced by tflint)
   - `versions.tf` -- `required_version` and `required_providers`
   - `README.md` -- what the component is for, in prose. `task docs` adds its inputs and outputs, generated from `variables.tf` and `outputs.tf` (step 10)

2. Use snake_case for all resource names and variables (enforced by tflint `terraform_naming_convention`).

3. Do **not** add default tags/labels (`Environment`, `ManagedBy`, `Project`, etc.) -- they are injected by the root `terragrunt.hcl`.

4. Naming: resource names are env-first — `{env}-{component}-{resource}` (e.g. `development-cost-anomaly-monitor`). The environment token leads so names sort and scope by environment. Default tags come from the provider's `default_tags` (injected by the root config).

5. Create `live/_envcommon/aws/{name}.hcl` with:
   - `terraform` block pointing to `components/aws/{name}/`
   - `dependency` blocks for any upstream components
   - `inputs` block wiring dependency outputs to variables

6. Create `live/aws/{account}/{region}/{env}/{name}/terragrunt.hcl` for each target environment:
   ```hcl
   include "root" {
     path = find_in_parent_folders("root.hcl")
   }

   include "envcommon" {
     path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/{name}.hcl"
     merge_strategy = "deep"
   }

   inputs = {
     # environment-specific overrides here
   }
   ```
   `find_in_parent_folders("root.hcl")` names the file explicitly — a bare
   `find_in_parent_folders()` fails on the installed Terragrunt because the leaf
   itself is a `terragrunt.hcl`. The envcommon path anchors on `cloud.hcl` (the
   `live/aws/` marker) and `merge_strategy = "deep"` merges the leaf `inputs` over
   the envcommon wiring.

7. Add the component to `docs/architecture.md`'s `## Layer Breakdown` table for its
   layer, and name it in the layer list in `CLAUDE.md`.
   `scripts/check-architecture-components.sh` gates both inventories against the
   tree in both directions, so an undocumented component fails CI on its first PR.

8. Declare the component's teardown posture. If it holds an `aws_s3_bucket`,
   `aws_rds_cluster`, `aws_dynamodb_table` or `aws_secretsmanager_secret`, it
   either wires a `force_destroy_buckets` lever through every teardown-gate
   attribute those types need, or it is named in the `EXEMPT` table in
   `scripts/check-teardown-gates.py` with the reason. A partly-gated component
   empties its data and then wedges on what it still protects.

9. Write `components/aws/{name}/tests/{name}.tftest.hcl`. Every other root carries
   a suite that runs at `command = plan` against a `mock_provider`, so it needs no
   credentials. Assert what the component composes — names, policy statements,
   variable validations — locating statements by `Sid` rather than by position.

10. Run `task docs`, then `task check` — formatting, the README blocks, validation,
    lint, the `tofu test` suites, and every gate under `scripts/`. CI runs all of it, and also checkov and zizmor, the
    locked providers' vulnerability scan, the required-inputs check, the PR plan and
    the tenant re-render.

11. CI auto-discovers the new component from the tree (`git ls-files`) -- the validate, test and (for a `workload-development` leaf) plan matrix entries materialize on the next PR with no workflow edit.

## Adding a Multi-Tenant Component

Follow the standard component steps above, plus:

1. Create `components/aws/{name}/modules/tenant/` sub-module with its own `variables.tf` and `outputs.tf`.

2. Define a `tenants` variable in the root module:
   ```hcl
   variable "tenants" {
     description = "Map of tenant configurations"
     type = map(object({
       # tenant-specific fields with defaults
     }))
     default = {}
   }
   ```

3. Instantiate the tenant module with `for_each`:
   ```hcl
   module "tenant" {
     source   = "./modules/tenant"
     for_each = var.tenants
     name     = each.key
     # pass each.value fields
   }
   ```

4. Use the shared workload identity module (`modules/aws/workload-identity/`) for pod IAM roles.

The multi-tenant components are `druid`, `pipeline`, `governance` and `tenant-substrate` — four, each declaring `var.tenants` with a no-doubled-env validation on the tenant key.

## Adding a Tenant

Edit the environment's `terragrunt.hcl` for the component and add an entry to the `tenants` map:

```hcl
# live/aws/workload-staging/us-east-1/staging/druid/terragrunt.hcl
inputs = {
  tenants = {
    existing-tenant = { ... }
    new-tenant = {
      rds_min_acu = 0.5
      rds_max_acu = 8
      msk_enabled = true
    }
  }
}
```

Each component's `variables.tf` documents the full tenant schema with defaults.

## Adding a New Environment

1. Copy an existing environment directory: `cp -r live/aws/{account}/{region}/development/ live/aws/{account}/{region}/<env>/`
2. Update the new `env.hcl` with the environment name and any changed metadata
3. If targeting a new account, create the corresponding `account.hcl`
4. Adjust component inputs (node counts, feature toggles, etc.)
5. Add the environment to `deploy.yml` and optionally `destroy.yml` dispatch inputs
6. Create the state backend: `task init-backend REGION=<region>` (it resolves the account id from the caller identity), or `./scripts/init-backend-aws.sh <account_id> <region>` directly

## Adding a New Region

1. Create the region directory: `live/aws/{account}/{new-region}/`
2. Add a `region.hcl` with the region identifier
3. Copy environment directories from an existing region and adjust inputs
4. Create the state backend in the new region: `task init-backend REGION=<region>` (it resolves the account id from the caller identity), or `./scripts/init-backend-aws.sh <account_id> <region>` directly

## Code Style

- **OpenTofu, not Terraform** -- use `tofu` CLI, never `terraform`
- **Formatting** -- `tofu fmt` style (2-space indent, aligned `=`)
- **Documentation** -- all variables and outputs must have `description`
- **Naming** -- snake_case everywhere
- **Tags** -- never duplicate default tags in components
- **Dependencies** -- wiring goes in `live/_envcommon/aws/`, not in the component
- **State** -- one state file per component per environment, S3 backend with native locking
- **Components** -- always under `components/aws/{name}/`, never at the top level
