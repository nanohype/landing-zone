# First-Time AWS Deploy

Walkthrough for provisioning a brand-new AWS environment from a fresh account through to a running EKS cluster reconciled by ArgoCD against `eks-gitops`.

Assumes you have an AWS account and `root` access (the email/password used to sign up). If you don't, see [Account & Identity Setup](#account--identity-setup) first.

## Prerequisites

| Tool | Install | Why |
|---|---|---|
| AWS CLI v2 | `brew install awscli` | sign-in, account ops, quota |
| OpenTofu | `brew install opentofu` | resource provisioning |
| Terragrunt | `brew install terragrunt` | environment orchestration |
| kubectl | `brew install kubectl` | post-deploy verification |
| Task | `brew install go-task/tap/go-task` | runs the Taskfile wrappers |

## Account & Identity Setup

The root account (the email you signed up with) should never be used for daily work. Bootstrap an IAM Identity Center admin user instead.

### 1. Enable IAM Identity Center

This is the AWS equivalent of Microsoft Entra ID — federated SSO sitting on top of IAM.

1. Sign in as root at <https://signin.aws.amazon.com> using the signup email
2. Console → search **"IAM Identity Center"** → click **Enable**
3. Pick an **Identity source**: Identity Center directory (built-in) is the simplest. Microsoft Entra ID or Okta if you have them.
4. Note your **AWS access portal URL** (looks like `https://d-1234567890.awsapps.com/start`)

### 2. Create your admin user

IAM Identity Center → **Users → Add user**:

- Username: `<yourname>-admin`
- Email: a real address you control (must verify)
- First/Last name: yours
- Display name: `<Your Name> Admin`

After creation, set the user's password via the email verification link.

### 3. Create a permission set + assign

IAM Identity Center → **Permission sets → Create permission set**:

- Predefined permission set → **AdministratorAccess**
- Session duration: 12 hours
- Name: `AdministratorAccess`

Then **AWS accounts** → select your account → **Assign users or groups** → pick `<yourname>-admin` → attach the `AdministratorAccess` permission set.

### 4. Enable MFA on the admin user

IAM Identity Center → **Settings → Authentication → MFA settings**:

- Prompt users for MFA: **Every time they sign in**
- MFA types: **Authenticator apps** (TOTP)

When you next sign in as `<yourname>-admin`, you'll be forced to enroll. Use any TOTP app (1Password, Authy, Microsoft/Google Authenticator).

### 5. Lock down the root account

While still signed in as root, AWS console → top-right account name → **Security credentials**:

- **Account security recommendations** → MFA → **Assign MFA device** → register a TOTP method
- Generate a long random password (64+ chars) → store in password manager. You should not use root for anything except billing and account-deletion scenarios.

Sign out as root. Sign in via the IAM Identity Center portal URL as `<yourname>-admin` from now on.

### 6. Configure local CLI

```bash
aws configure sso
# SSO start URL: <your access portal URL>
# SSO Region: us-east-1 (or wherever Identity Center is hosted)
# CLI default region: us-east-1
# CLI default output: json
# Profile name: workload-development (or whatever)

aws sso login --profile workload-development
aws sts get-caller-identity --profile workload-development
```

Export `AWS_PROFILE=workload-development` (or set it per-shell) so Terragrunt picks it up automatically.

## Pre-Deploy Setup

### 7. Update `account.hcl`

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "account: $ACCOUNT_ID"
```

Edit `live/aws/workload-<env>/account.hcl`:

```hcl
locals {
  account_id    = "<your-account-id>"
  account_alias = "workload-<env>"
}
```

### 8. Bootstrap the state backend

Creates an S3 bucket `{account_id}-{region}-tfstate` with versioning + encryption. Idempotent.

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
./scripts/init-backend-aws.sh $ACCOUNT_ID us-east-1
```

### 9. Service quotas

AWS imposes per-region quotas on resources like EC2 instances, EIPs, NAT Gateways, and VPCs. Defaults for a new account are very tight (e.g., 5 EIPs, 5 VPCs per region, 32 vCPUs for On-Demand standard instances).

Check current limits:

```bash
aws service-quotas list-service-quotas --service-code ec2 --region us-east-1 \
  --query "Quotas[?QuotaCode=='L-1216C47A'].{Quota:QuotaName,Limit:Value}" \
  --output table
```

`L-1216C47A` is "Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances." For prod EKS with Karpenter, you want at least 256.

File an increase via console or CLI:

```bash
aws service-quotas request-service-quota-increase \
  --service-code ec2 \
  --quota-code L-1216C47A \
  --desired-value 256 \
  --region us-east-1
```

Most On-Demand quota increases are auto-approved within 15-30 minutes. EIP increases can take longer (manual review).

### 10. Decide on public vs private cluster endpoint

Every committed `cluster` leaf is **private by default** — the API endpoint is reachable only from inside the VPC (bastion/VPN), and the tree plans clean with no endpoint input at all. Posture is not hand-edited into the tree; it is supplied at apply time as two `TF_VAR`s (see [inputs.md](inputs.md#eks-api-endpoint-posture)). rackctl sets them from `rackctl.yaml`, auto-detecting your egress IP when you ask for public access without an allow-list.

To reach the API from your laptop on a manual deploy, export the pair before `task apply ... COMPONENT=cluster`:

```bash
export TF_VAR_cluster_endpoint_public_access=true
export TF_VAR_cluster_endpoint_public_access_cidrs="[\"$(curl -s https://checkip.amazonaws.com)/32\"]"
```

Leave them unset for a private endpoint. A public endpoint with an empty allow-list is rejected at plan time — there is no `0.0.0.0/0` fallback.

## Deploy

```bash
cd <repo-root>

task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=network            # ~3-5 min
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=cluster            # ~15-25 min
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=secrets            # ~2 min
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=cluster-addons     # ~5-10 min
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=observability
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=managed-monitoring
DNS_DOMAIN=<the environment's domain> task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=dns
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=bedrock-guardrail
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=agent-iam
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=cluster-bootstrap  # ~5-10 min
```

Replace `<env>` with `development`/`staging`/`production` and account accordingly.

After `bedrock-guardrail`'s first apply in development, plan it again before `agent-iam`: the second plan must be empty. One that is not would update the guardrail and publish a new numbered version at every apply ([bedrock-guardrail's README](../components/aws/bedrock-guardrail/README.md)), so stop there and report it.

`cluster-bootstrap` reads `cluster-addons`, `dns` and `managed-monitoring`, so all three apply before it, and in staging and production `managed-monitoring` reads `observability`. `agent-iam` reads `cluster`, `secrets` and `bedrock-guardrail`. It applies before `cluster-bootstrap` because it creates `<cluster_name>-agent-platform-operator`, the role `cluster-bootstrap` names on the cluster for the agent-platform operator that ArgoCD then installs. In staging and production, write the account's alert parameters before `observability` plans ([Alert recipients](operations.md#alert-recipients)). `dns` takes the domain from the shell, not the leaf, and its first apply waits on the wildcard certificate until the zone is delegated ([Domains](operations.md#domains)). The rest of an environment follows the [deployment order](operations.md#deployment-order), and `scripts/check-deploy-order.py` holds this sequence to the same dependencies.

Amazon Managed Grafana authenticates through IAM Identity Center (`managed-monitoring`'s `amg_authentication_providers` defaults to `["AWS_SSO"]`), so Identity Center must be enabled for the organization, as in step 1 above, before an environment's `managed-monitoring` applies. `cluster-bootstrap` waits on `managed-monitoring` in every workload environment and on the hub. Without Identity Center the Grafana workspace fails to create, `cluster-bootstrap` cannot apply (`run --all` skips it), and the cluster gets neither Cilium nor ArgoCD.

### Get kubectl access (after `cluster` succeeds)

```bash
aws eks update-kubeconfig --name <env>-platform --region us-east-1 --profile workload-<env>
kubectl get nodes
```

### Watch the GitOps reconcile (after `cluster-bootstrap`)

```bash
kubectl -n argocd get applications --watch
```

Bootstrap creates the App-of-Apps Application pointing at `eks-gitops`. Applications progress `OutOfSync` → `Syncing` → `Healthy` over ~15-25 min. Karpenter provisions nodes as addons schedule.

## Post-Deploy

### Wire Pod Identity role ARNs into eks-gitops

`cluster-addons` outputs the real role ARNs that need to replace the `000000000000` placeholders:

```bash
cd live/aws/workload-<env>/us-east-1/<env>/cluster-addons
terragrunt output -json pod_identity_role_arns
terragrunt output -json s3_bucket_names
```

Edit each `eks-gitops/addons/*/values-<env>.yaml`, replace the placeholder account IDs with the real values. Open PR → merge → ArgoCD reconciles.

### Observability endpoints (wired automatically)

`managed-monitoring` (the AMP + AMG component) publishes its endpoints to source, and the gitops layer resolves them with no hand-editing:

- The AMP query + remote-write URLs go to a Secrets Manager secret. External Secrets syncs them into the cluster, where **grafana-agent** reads `AMP_REMOTE_WRITE_URL` from the synced Secret and the **dashboards data source** templates its AMP URL from it via `GrafanaDatasource.valuesFrom`.
- The AMG workspace URL goes to SSM. `cluster-bootstrap` reads it and stamps it onto the ArgoCD cluster Secret as the `monitoring/grafana-url` annotation, which the dashboards ApplicationSet injects into the `Grafana` CR's external URL.

So once `managed-monitoring` is applied and External Secrets plus the `aws-secrets-manager` ClusterSecretStore are healthy, the endpoints flow automatically — there is nothing to substitute by hand, in any environment including the hub.

The Grafana token needs no hand either. `managed-monitoring` creates the workspace's service account and seeds its first token in `<cluster_name>-grafana-token`, the secret the catalog's ExternalSecret reads. From then on the catalog's grafana-token-rotator CronJob owns the value and replaces it weekly, inside AMG's 30-day token limit, and a later apply leaves it alone. The rotator mints each token from the workspace and service account the secret names, not from the old token, so a cluster that sat stopped past the token's 30 days gets a working one on the rotator's next run.

**Smoke test** (after the agent rolls out): query `count(kube_customresource_status_phase)` in the AMG explore view and confirm it's non-zero, or check the grafana-agent pod logs for successful `prometheus.remote_write` to AMP (no 4xx/SigV4 errors).

### Verify

```bash
kubectl -n argocd get applications
kubectl get pods -A | grep -vE 'Running|Completed'
```

## Optional Add-Ons

```bash
# Druid analytics tenant
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=druid
```

## App platform tenants

App workloads (the Platform tenants deployed through eks-gitops) run on the
operator-reconciled `<env>-<app>-tenant` role, as the operator-owned
`tenant-runtime` ServiceAccount. Everything the role grants is generated from
the app's `Platform` CR: Bedrock model access from `spec.identity`
(`allowedModelFamilies` / `allowedModels`), the substrate grants (DynamoDB, SQS,
S3, Secrets Manager, …) from `spec.datastores`, and SES / EventBridge Scheduler
from `spec.identity.capabilities`. The stores themselves are provisioned by the
generic `tenant-substrate` component from that same declaration. Bring a tenant
up in this order:

1. `agent-iam` (tenant boundary, baseline, operator role), applied after
   `bedrock-guardrail` in the core Deploy sequence above.
2. `task apply … COMPONENT=tenant-substrate` — provisions the tenant's declared
   datastores (its `var.tenants` map is rendered from the Platform CRs) and,
   for a Platform that declares `ses`, its sending domain
   (`docs/operations.md`, SES sending).
3. Apply the app's `Platform` CR. The operator mints the tenant role, generates
   its datastore-access + capability-access policies, creates the
   `tenant-runtime` ServiceAccount, and binds it via a Pod Identity association.
   Wait for `Ready`.
4. Register the app's ApplicationSet entry in eks-gitops; ArgoCD syncs the
   chart.

Design facts at this seam:

- **The kill-switch reaches app pods.** A BudgetPolicy breach detaches the
  baseline from the tenant role — model access zeroes instantly while
  substrate access persists, so the app degrades to its no-LLM behavior
  instead of falling over.
- **One privilege domain per Platform.** App pods and AgentFleet pods share
  the tenant role; workloads that must not share substrate access belong in
  separate Platforms.
- **Model changes are spec changes.** Pointing an app at a new model is a
  `platform.yaml` edit converged by the operator — no tofu plan, no IAM edit.

## Cost Reality

Approximate $/day at default sizes:

| Setting | Development | Production |
|---|---|---|
| EKS control plane | $2.40 | $2.40 |
| System node pool | $8 (2× m7g.xlarge) | $12 (3× m7g.xlarge) |
| Karpenter-provisioned addons | $5-15 | $25-50 |
| NAT Gateways (3) + EIPs | $3 | $3 |
| S3 + EBS | $0.50 | $1.50 |
| Secrets Manager + Route 53 | $0.30 | $0.30 |
| **Baseline** | **~$19-29/day** | **~$44-69/day** |
| +Managed monitoring (AMP+AMG) | +$3/day | +$5-8/day |
| +Druid | +$40/day | +$50/day |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `aws sso login` opens browser but auth never completes | popup blocker, or wrong start URL | Verify URL with `aws configure sso list`. Try `aws sso login --no-browser` for a code-based flow. |
| `Unable to locate credentials` from terragrunt | `AWS_PROFILE` not set | `export AWS_PROFILE=workload-<env>` |
| `terragrunt: Working dir components/aws/X does not exist` | envcommon source path bug | Path must be `${dirname(find_in_parent_folders("cloud.hcl"))}/../../components/...` (`../..`) |
| `LimitExceeded: ... vCPUs ... cannot be increased` during cluster | quota too low | Request increase via Service Quotas console / `aws service-quotas request-service-quota-increase` |
| EKS cluster create fails with `InvalidParameterException` re: SG/subnet | network module didn't fully complete | Re-apply `network`, then re-apply `cluster` |
| `cluster-bootstrap` connects but fails RBAC | IAM principal not in cluster access entries | Update `live/aws/workload-<env>/.../cluster/terragrunt.hcl` access_entries map, re-apply `cluster` |
| ArgoCD apps stuck in OutOfSync, "repository not accessible" | eks-gitops URL wrong or repo private | Verify https://github.com/nanohype/eks-gitops loads anonymously |
| Addons stuck Pending | Karpenter not provisioning | `kubectl get nodepool && kubectl describe nodepool default` |

## Execution model: local (default) vs CI

`deploy` and the end-to-end harness run **locally** with your SSO credentials —
the `aws sso login --profile workload-<env>` + `AWS_PROFILE` setup above is all
you need. There is no GitHub Actions runner in the default model; `task apply`
and `task e2e` execute on your machine against the target account.

The repo also ships GitHub Actions workflows (`deploy.yml`, `destroy.yml`,
`e2e.yml`) for an **optional** CI path. Those assume a GitHub→AWS OIDC role,
which the `github-oidc` component provisions (the OIDC provider + a repo-scoped
deploy role). Apply it once per account with your admin/SSO creds, then wire its
output into GitHub Actions *secrets* on the environment each workflow declares
(never variables: the repository is public, and a variable is printed unmasked
in the log of every step that reads it):

```bash
task apply ACCOUNT=workload-<env> REGION=us-east-1 ENVIRONMENT=<env> COMPONENT=github-oidc
cd live/aws/workload-<env>/us-east-1/<env>/github-oidc && terragrunt output -raw deploy_role_arn
# deploy.yml / destroy.yml: secrets on the <env> GitHub Environment
# (Settings > Environments > <env> > Environment secrets). gh reads each value
# from stdin, so neither lands in shell history:
gh secret set DEPLOY_ROLE_ARN   --env <env> --repo nanohype/landing-zone   # the printed ARN
gh secret set DEPLOY_ACCOUNT_ID --env <env> --repo nanohype/landing-zone   # the workload-<env> account's 12-digit id
# e2e.yml: a secret on the e2e environment. The run targets this role's account,
# whatever the account_dir input says: nothing else states the target in CI.
gh secret set E2E_AWS_ROLE_ARN  --env e2e   --repo nanohype/landing-zone
# Local exec does not need any of this.
```

Each workflow masks these before anything prints: the first step that receives
one runs `scripts/mask-aws-ids.sh`, which registers the account id and the ARN
with the runner's log masker, so the log shows `***` wherever either appears.
Each also fails while one of its names is still set as a variable, or is set as
a repository or organization secret (`--env` left off `gh secret set`); if you
set these as variables before, delete them (`gh variable delete <NAME> --env <env>`,
or without `--env` for a repository variable; an organization-level name is
fixed by narrowing its repository access, or `--org <org>` if nothing else uses
it). The migration steps and what
stays visible are in
[operations.md](operations.md#account-ids-in-the-actions-logs).

Only `workload-development` has a `github-oidc` leaf today. For staging and
production, create the `live/aws/workload-<env>/us-east-1/<env>/github-oidc/`
leaf first; the `task apply` above has nothing to run until it exists.

`deploy.yml` and `destroy.yml` declare `environment: <env>` and read the
`DEPLOY_ROLE_ARN` and `DEPLOY_ACCOUNT_ID` secrets, which are set on GitHub
Environments only, so each of `development`, `staging` and `production` carries
its own account's role and id. A GitHub secret an environment does not set falls
back to the repository's and then the organization's, which is why these are not
`AWS_ROLE_ARN` and `TERRAGRUNT_ACCOUNT_ID` (the plan-role pair on the `plan`
environment): a shared name invites setting it once at repository level, where an
environment that forgot its own would silently use the plan role and that
account's id. Both workflows refuse to run while either `DEPLOY_*` name is set at
repository or organization level, or as a variable anywhere, fail before
assuming anything when the environment does not set either one, and fail after
assuming the role when its account is not `DEPLOY_ACCOUNT_ID`. They run only the
`workload-<env>` leaves; see
[operations.md](operations.md#deployyml----manual-deploy).

The role ships with **no permissions** — its trust is scoped to the four GitHub
Environments the deploy, destroy and e2e workflows declare
(`repo:nanohype/landing-zone:environment:development`,
`repo:nanohype/landing-zone:environment:staging`,
`repo:nanohype/landing-zone:environment:production` and
`repo:nanohype/landing-zone:environment:e2e`; the `workload-development` leaf
narrows that to `development` and `e2e`), never the `plan` or `drift`
environment the read-only plan role trusts — and you attach the policies CI needs via the
component's `managed_policy_arns`: a scoped set, or `AdministratorAccess` (or
`IAMFullAccess`), which the component accepts only under a permissions boundary.
That rule checks those two policy names; a customer managed policy allowing
`iam:*` passes it and needs the same boundary on your own decision. Skip this
component entirely if you only run locally.

The `workload-development` leaf does the second: `managed_policy_arns =
["arn:aws:iam::aws:policy/AdministratorAccess"]` with `create_permissions_boundary
= true`, which creates the `github-actions-boundary` policy and puts it on both
the deploy and the plan role; the `ecr-public-pull` leaf beside it puts the same
boundary on the ECR Public pull role. The boundary allows everything, so
`AdministratorAccess` and `ReadOnlyAccess` stay the effective grants, and denies
what a CI session must never do directly, as itself:

- change the boundary, the roles a `github-oidc` leaf creates (this leaf's two
  by ARN, and every role tagged `Component = github-oidc`, the ECR Public pull
  role included) or the GitHub OIDC provider, or retag `Component` off one of
  those roles (other tags stay writable: the root config stamps a per-commit
  `Revision` tag on everything);
- strip a permissions boundary from any role or user;
- assume a role, or create an IAM user, console password, access key or
  service-specific credential;
- write to Organizations or to account settings (leave the organization, close
  the account, change its contacts or regions); the reads stay open, because
  `managed-monitoring`'s Identity Center workspace reads the organization as the
  caller;
- disable CloudTrail, GuardDuty, Config, Security Hub or Access Analyzer (the
  verbs of `org-scp`'s `DenyDisablingSecurity`, which ships unattached);
- change SES receiving (receipt rules, rule sets, receipt filters), create an
  S3 access point or a multi-Region one, or change a domain registration's
  nameservers, contacts, transfer lock or transfer, push it or delete it, none
  of which any component here manages;
- touch what else the account holds, as the owner names it in an SSM parameter:
  every S3 action on those buckets and their objects, every change to those
  hosted zones and CloudFront distributions, and any write to the parameter
  itself ([operations.md](operations.md#what-the-ci-roles-may-not-touch)).

That makes it a guard against direct self-modification and long-lived
credentials, not containment of a job that sets out to escape it. It does not
require the roles a deploy creates to carry it: a dozen components create
roles, most with no boundary input, so that rule would fail the first deploy.
So a `development` or `e2e` job can create a role with `AdministratorAccess`
trusting this account's GitHub OIDC provider, request a fresh token in the same
job and call `sts:AssumeRoleWithWebIdentity`, which is unauthenticated and so
never evaluated against this boundary, and from that role undo any of the
above. The controls that carry the weight against a deliberate job are the
ones on who can run it: the deployment-branch policies on `development` and
`e2e`, and `e2e`'s required reviewers (below). Section 1 of
[threat-model.md](threat-model.md) states the residual.

Apply the leaf locally with the account's own admin credentials, not from
`deploy.yml`:

```bash
TERRAGRUNT_ACCOUNT_ID=<workload-development account id> AWS_PROFILE=<its admin profile> \
  task apply ACCOUNT=workload-development REGION=us-east-1 ENVIRONMENT=development COMPONENT=github-oidc
```

Once it is applied, a `deploy.yml` plan of this leaf, or of `component=all`,
shows only the per-commit `Revision` tag there, which the boundary leaves
writable, so an apply of it goes through; any other change it would make fails
with `AccessDenied`. Changing
the boundary or either role is always a local apply. A `destroy.yml` run with
`component=all` fails at this leaf and the `ecr-public-pull` leaf by design
([operations.md](operations.md#destroyyml----manual-destroy)). The boundary's
name and description are fixed once applied: both are replace-on-change, and
AWS refuses to delete a policy while a role uses it as a boundary, so renaming
it means taking it off both roles in a local apply first.

Before attaching any policy, give every environment the role trusts a
deployment-branch policy in the repository settings (main, or protected
branches), and required reviewers on `staging`, `production` and `e2e`. The
trust names environments, not refs: a job that declares `environment: production`
presents the same `sub` from any branch, and `deploy.yml`, `destroy.yml` and
`e2e.yml` can be dispatched from any branch. An environment that does not exist
yet is created unprotected the first time a workflow names it.

The `AWS_ROLE_ARN` secret on the `plan` environment is the development
account's **plan** role (`plan_role_arn`), which ci.yml's plan job assumes from
`environment: plan`. drift.yml assumes each staging or production account's own
plan role from a different environment, `drift`, which admits `main` only, and
reads it from `DRIFT_PLAN_ROLE_ARNS`, a secret on that environment mapping
account directory to `plan_role_arn` (see
[operations.md](operations.md#driftyml----drift-detection)). The deploy role
trusts neither environment, so a `deploy_role_arn` in either secret makes PR
plans or drift detection fail at the credential step; in drift.yml that failure
files a `drift-error` issue for each of the account's leaves and turns the run
red.

Arming drift detection takes a plan role in every account directory that holds
a `staging` or `production` leaf (`workload-staging`, `workload-production`,
`network` and `backup`): the account's state backend created, one
`github-oidc` leaf per account with `plan_allowed_subject_claims =
["environment:drift"]` applied locally with that account's credentials, and its
`plan_role_arn` recorded in the `DRIFT_PLAN_ROLE_ARNS` secret on the `drift`
environment once that account's `staging` and `production` leaves have been
applied. The per-account list is in
[operations.md](operations.md#arming-drift-detection-one-plan-role-per-account).

**Required before any of those leaves:** the `drift` GitHub Environment, with a
deployment-branch policy admitting `main` only and no required reviewers, and
the `DRIFT_PLAN_ROLE_ARNS` secret on it (single-line JSON, set on no repository
or organization level, as a secret or as a variable). Create the environment
before drift.yml declares it: a workflow naming a missing environment creates it
unprotected.

```bash
gh api -X PUT repos/nanohype/landing-zone/environments/drift \
  -F 'deployment_branch_policy[protected_branches]=false' \
  -F 'deployment_branch_policy[custom_branch_policies]=true'
gh api -X POST repos/nanohype/landing-zone/environments/drift/deployment-branch-policies \
  -f name=main -f type=branch
jq -c . drift-plan-role-arns.json | gh secret set DRIFT_PLAN_ROLE_ARNS --env drift --repo nanohype/landing-zone
```

The component holds the trust to that environment, keyed on the account rather
than on the leaf's directory (envcommon passes every environment the account
holds as `account_environments`): in an account holding `staging` or
`production`, `plan_allowed_subject_claims` must be exactly
`["environment:drift"]` and `github_repos` exactly `["landing-zone"]`, even for
a leaf under that account's `development` directory; `environment:plan` is
refused outside the development-only account; and an account holding neither
(management, fleet, shared-services) takes `create_plan_role = false`. Delete
any `DRIFT_PLAN_ROLE_ARNS` variable, at repository level or on the `drift`
environment, before the drift change merges, and never run drift.yml with debug
logging while one exists: a debug run traces the value of a variable, unmasked. The full checklist is in
[operations.md](operations.md#required-before-any-staging-or-production-plan-role).

## End-to-end validation (`task e2e`)

A single manual command provisions a throwaway substrate, installs the operator,
deploys a tenant via GitOps, installs a service (`ts-service` with
`k8s-app-tenant`) and an agent (the `proof-of-concept` composite) from the
[nanohype catalog](https://github.com/nanohype/nanohype) at one tag, asserts
tenant-role + cloudgov conformance, and tears everything down. Both apps must
answer `GET /health`, and the agent must answer a harmless question and have one
with a made-up US social security number blocked by the platform guardrail. The
run builds their images for arm64 and pushes them to an ECR repository of its own,
`<cluster>-e2e`, which the teardown deletes. The cloudgov audit covers every
Platform on the cluster, so the run waits for all of them first, and a failure
names what the audit's exit code means: 2 for findings, 3 for something it could
not check. The run refuses to start if the credentials are for another account,
the account cannot use the agent's model, or the cluster already exists, and a refused run destroys no infrastructure. From
the first apply on, teardown runs from an EXIT trap, so a failing step or Ctrl-C
still tears down, and a zero-billable check at its end fails the run and names anything left
billing. The run keeps its own kubeconfig and never uses your current kubectl
context. It also keeps its own clock: 58 minutes in, it stops applying and waiting,
fails, and spends the rest of the workflow's 90 minutes on the teardown. A run
killed outright, such as a cancelled workflow run, stops before teardown finishes,
so check the account after one:

```bash
E2E_ACCOUNT_ID=<account-id> AWS_PROFILE=workload-<env> task e2e
```

It's real, billable AWS (~$0.60-1.20 for a 60-90 min run on the development tree) and is
**never scheduled** — run it on demand to confirm the whole stack still holds
together. Besides the tools above it needs Node with npm, and a Docker that builds
`linux/arm64`.

The account must already have access to the agent's model, Claude Sonnet 5, in the
run's region. The first call to a model subscribes the account through AWS
Marketplace, and the agent's own role may not do that. In an account that has never
used it, someone with Marketplace rights calls the model once; an account new to
Anthropic's models also submits its use case first. The run checks with
`aws bedrock get-foundation-model-availability`, and never calls the model or
subscribes on its own to get access. See `scripts/e2e.sh` for the full set of knobs and prerequisites.
