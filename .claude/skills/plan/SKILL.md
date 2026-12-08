---
name: plan
description: Run terragrunt plan for a specific environment and component
argument-hint: <environment> [component]
user-invocable: true
allowed-tools: Bash(task plan *)
---

Run `task plan` for the given environment and optional component.

**Arguments:**
- `$ARGUMENTS[0]` — environment (development, staging, production) — required
- `$ARGUMENTS[1]` — component name (network, cluster, druid, etc.) — defaults to "all"

`task plan` needs the account and region too. Map the environment to its account
(region defaults to `us-east-1`):

| environment | account (`ACCOUNT`) |
|---|---|
| development | `workload-development` |
| staging | `workload-staging` |
| production | `workload-production` |

The `org` environment is not planned here: `live/aws/management/` is reference
wiring, and `task plan` refuses it. Its leaves are planned and applied in the
owner's private management repository (`live/aws/management/README.md`).

**Steps:**
1. Validate that the environment exists under `live/aws/<account>/us-east-1/<env>/`
2. If a component is specified, validate it exists at `live/aws/<account>/us-east-1/<env>/<component>/`
3. Run `task plan ACCOUNT=<account> REGION=us-east-1 ENVIRONMENT=$ARGUMENTS[0] COMPONENT=$ARGUMENTS[1]`
4. Summarize the plan output — resources to add/change/destroy

If no arguments are provided, ask which environment to plan.
