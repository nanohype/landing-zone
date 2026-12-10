# Runbooks

Step-by-step procedures for common operational scenarios.

## RB-001: Drift Detected

**Trigger:** GitHub issue created by `drift.yml` with the `drift` label.

### Triage

1. Open the GitHub issue and read the plan output
2. Identify what changed and classify the cause:
   - **Manual console change** — someone modified a resource outside of OpenTofu
   - **AWS-initiated change** — AWS updated a default, deprecated a setting, or auto-scaled a resource
   - **Upstream dependency** — another system modified a shared resource
   - **Provider update** — a new provider version reads attributes differently

### Remediate

**If the drift should be reverted** (unauthorized change):

```bash
task apply ACCOUNT=workload-production ENVIRONMENT=production COMPONENT=<component>
```

This brings the resource back to the declared state.

**If the drift should be adopted** (legitimate change):

1. Update the component's `variables.tf` defaults or the environment's `terragrunt.hcl` inputs to match the current state
2. Plan to confirm zero diff: `task plan ACCOUNT=workload-production ENVIRONMENT=production COMPONENT=<component>`
3. Open a PR with the changes

### Close Out

1. Close the GitHub issue with a comment explaining the cause and resolution
2. If the drift was unauthorized, investigate how it happened and whether access controls need tightening

---

## RB-002: State Lock Stuck

**Symptom:** `Error acquiring the state lock` when running plan or apply.

### Identify the Lock Holder

OpenTofu uses native S3 conditional writes for locking (`use_lockfile = true`). The lock is an object beside the state, at the state's key with `.tflock` appended. `live/root.hcl` keys a leaf's state by its environment and then its path under `live/`, so the leaf at `live/aws/<account>/<region>/<env>/<component>/` keeps its state at `<env>/aws/<account>/<region>/<env>/<component>/terraform.tfstate`. From the leaf's directory, `terragrunt render --format json | jq -r .remote_state.config.key` prints the key.

1. Check if another `plan` or `apply` is still running (CI workflow, colleague, etc.)
2. Check the S3 bucket for a `.tflock` file:
   ```bash
   aws s3 ls s3://<account_id>-<region>-tfstate/<env>/aws/<account>/<region>/<env>/<component>/
   ```

### Force Unlock (if safe)

Only force-unlock if you are certain no other operation is in progress.

```bash
cd live/aws/<account>/<region>/<env>/<component>
terragrunt force-unlock <lock-id>
```

If `force-unlock` cannot release it, delete the lock object directly:

```bash
aws s3 rm s3://<account_id>-<region>-tfstate/<env>/aws/<account>/<region>/<env>/<component>/terraform.tfstate.tflock
```

### Prevention

- Avoid running `apply` from local machines when CI is active
- Use the `deploy.yml` workflow for all applies to serialize operations

---

## RB-003: Break-Glass Access

**When:** production incident requiring elevated AWS access beyond normal SSO permissions.

**The role exists only where a leaf creates it.** An account has a break-glass role once its
`break-glass` leaf names a trusted account, the management account, in `trusted_account_ids`
and is applied. The component refuses an empty list, so if the account's leaf names none,
there is no role to assume. Standing the role up is in
[the component README](../components/aws/break-glass/README.md#deploy).

### Assume the Break-Glass Role

The role is `<environment>-break-glass` in the workload account, for example
`production-break-glass`. Its ARN is the component's `role_arn` output, and the SSM parameter
`/<environment>/break-glass/role-arn` in that account. It trusts only the accounts in
`trusted_account_ids`, and only with MFA, so call from one of them with your MFA code:

1. Assume the role:
   ```bash
   aws sts assume-role \
     --role-arn arn:aws:iam::<workload_account_id>:role/<environment>-break-glass \
     --role-session-name "incident-<your-name>-$(date +%Y%m%d)" \
     --serial-number <your-mfa-device-arn> \
     --token-code <current-mfa-code>
   ```
2. Export the returned credentials:
   ```bash
   export AWS_ACCESS_KEY_ID=<...>
   export AWS_SECRET_ACCESS_KEY=<...>
   export AWS_SESSION_TOKEN=<...>
   ```

### During the Incident

- The session lasts at most the leaf's `max_session_duration`, 3600 seconds (one hour) by default
- The role has `AdministratorAccess` under a permissions boundary that denies the IAM writes
  a session could use to outlast the incident, `sts:AssumeRole` and every `organizations:*`
  action ([the list](../components/aws/break-glass/README.md#what-it-builds))
- Assuming the role sends CloudTrail's `AssumeRole` record to the
  `<environment>-break-glass-alert` SNS topic. In staging and production the topic pages the
  account's paging URL, and in every account it emails the account's alert address and any
  `notification_emails` ([Alert recipients](operations.md#alert-recipients)). The record is also written to
  the `/<environment>/break-glass` log group, kept for 365 days
- Document every action you take

### Post-Incident

1. Let the session expire (do not extend unless necessary)
2. Unset the exported credentials
3. Write an incident report documenting:
   - Why break-glass was needed
   - What actions were taken
   - Whether any infrastructure changes need to be codified
4. Review with the security team whether the incident reveals gaps in normal access permissions

---

## RB-004: Failed Apply / Partial State

**Symptom:** `apply` failed midway, leaving some resources created and others not.

### Do NOT Destroy

A partial apply means some resources exist in state and in AWS. Running `destroy` may fail or leave orphaned resources. Instead:

### Assess the Damage

1. Run `plan` to see what OpenTofu thinks the current state is:
   ```bash
   task plan ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=<component>
   ```
2. Review the plan output — it will show what still needs to be created/updated

### Fix and Re-Apply

1. Fix the root cause of the failure (permissions, quota, invalid input, etc.)
2. Re-run apply:
   ```bash
   task apply ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=<component>
   ```
3. OpenTofu is idempotent — it will skip already-created resources and create/update the remaining ones

### State Corruption Recovery

If the state file itself is corrupted:

1. S3 versioning is enabled — list previous versions. The key is the leaf's environment and then its path under `live/`, as [RB-002](#rb-002-state-lock-stuck) explains:
   ```bash
   aws s3api list-object-versions \
     --bucket <account_id>-<region>-tfstate \
     --prefix <env>/aws/<account>/<region>/<env>/<component>/terraform.tfstate
   ```
2. Download a known-good version:
   ```bash
   aws s3api get-object \
     --bucket <account_id>-<region>-tfstate \
     --key <env>/aws/<account>/<region>/<env>/<component>/terraform.tfstate \
     --version-id <version-id> \
     terraform.tfstate.backup
   ```
3. Upload it as the current version:
   ```bash
   aws s3 cp terraform.tfstate.backup \
     s3://<account_id>-<region>-tfstate/<env>/aws/<account>/<region>/<env>/<component>/terraform.tfstate
   ```
4. Plan to verify the restored state matches reality

---

## RB-005: Adding a New AWS Account

### Prerequisites

- AWS Organizations access (management account)
- The new account must be a member of the organization

### Steps

1. **Create the account** in AWS Organizations (or import an existing one)

2. **Update org-identity** — add the account to `account_assignments` so SSO users can access it, in the management repository (docs/operations.md, Organization Components):
   ```bash
   cd live/aws/management/us-east-1/org/org-identity
   plan_file="$(mktemp -d)/plan.tfplan"
   terragrunt run -- plan -input=false -out="$plan_file"
   terragrunt run -- apply -input=false "$plan_file"
   ```

3. **Update org-scp** — attach appropriate SCPs to the account's OU, in the management repository (docs/operations.md, Organization Components):
   ```bash
   cd live/aws/management/us-east-1/org/org-scp
   plan_file="$(mktemp -d)/plan.tfplan"
   terragrunt run -- plan -input=false -out="$plan_file"
   terragrunt run -- apply -input=false "$plan_file"
   ```

4. **Update org-security** — add the account to `member_accounts` for GuardDuty/Security Hub, in the management repository (docs/operations.md, Organization Components):
   ```bash
   cd live/aws/management/us-east-1/org/org-security
   plan_file="$(mktemp -d)/plan.tfplan"
   terragrunt run -- plan -input=false -out="$plan_file"
   terragrunt run -- apply -input=false "$plan_file"
   ```

5. **Create the state bucket** in the new account:
   ```bash
   ./scripts/init-backend-aws.sh <new_account_id> <region>
   ```

6. **Create the environment directory** by copying an existing one under
   `live/aws/<account>/<region>/<env>/`:
   ```bash
   cp -r live/aws/workload-development/us-east-1/development/ live/aws/<new-account>/<region>/<new-env>/
   ```

7. **Set the account metadata across the three scoped `.hcl` files** — each level owns a different value:
   - `live/aws/<new-account>/account.hcl` — the new account ID and alias (`account_id`, `account_alias`)
   - `live/aws/<new-account>/<region>/region.hcl` — the region
   - `live/aws/<new-account>/<region>/<new-env>/env.hcl` — the environment name and its metadata

8. **Deploy in dependency order:**
   ```bash
   task apply ACCOUNT=<new-account> ENVIRONMENT=<new-env>
   ```

---

## RB-006: EKS Cluster Upgrade

### Preparation

1. Check the [EKS release notes](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html) for the target version
2. Verify Karpenter, Cilium, and ArgoCD compatibility with the target Kubernetes version
3. Review the cluster-addons components for any version-pinned resources

### Upgrade Sequence

Always roll through environments: **development → staging → production**.

For each environment:

1. **Update the cluster version** in `live/aws/<account>/<region>/<env>/cluster/terragrunt.hcl`:
   ```hcl
   inputs = {
     cluster_version = "1.36"  # new version
   }
   ```

2. **Plan and review:**
   ```bash
   task plan ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=cluster
   ```
   Verify the plan shows an in-place update of the EKS cluster version, not a replacement.

3. **Apply:**
   ```bash
   task apply ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=cluster
   ```
   The EKS control plane upgrade takes 15–30 minutes.

4. **Verify cluster-bootstrap** — Cilium and ArgoCD should continue running. Plan to check:
   ```bash
   task plan ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=cluster-bootstrap
   ```

5. **Verify cluster-addons:**
   ```bash
   task plan ACCOUNT=workload-<env> ENVIRONMENT=<env> COMPONENT=cluster-addons
   ```

6. **Validate workloads** — check that pods are running, services are healthy, and Karpenter is provisioning nodes with the new version

7. **Wait for stabilization** before proceeding to the next environment. Monitor the `observability` alarms for any issues.

### Rollback

EKS does not support in-place downgrades. If the upgrade fails:
- Karpenter nodes will continue running the old kubelet version until recycled
- Fix forward by addressing compatibility issues
- In extreme cases, restore from backup and rebuild the cluster at the old version

## RB-007: Tearing Down a Wedged EKS Fleet Vend

The `fleet-vend` / `fleet-hub` roles provision EKS spokes. Teardown — a
`tofu destroy` driven by deleting the Crossplane `Cluster` — can wedge for two
reasons: a vend role that is create-complete may be destroy-incomplete, and
Karpenter + EKS leave AWS residue that `tofu destroy` never owned. This is the
order and the known wedges from live spoke teardowns.

### Let the Composition Drive the Order

1. Delete the tenant ApplicationSets (eks-gitops) first.
2. Delete the `Cluster` CR. This cascades both Workspaces' `tofu destroy`. The
   composition's `Usage` (of: cluster-stack, by: cluster-bootstrap) blocks
   cluster-stack's teardown until cluster-bootstrap is gone, so the bootstrap
   destroys against a live API endpoint (its `tofu destroy` needs the spoke API)
   before the cluster itself is torn down.
3. Destroy the standalone substrate: the `fleet-vend` / `fleet-hub` roles, the
   tfstate bucket, the hub cluster.

### Create-Complete ≠ Destroy-Complete

The vend/hub roles minted everything on the create path but were missing a few
destroy-path permissions; each surfaced as a `tofu destroy` 403:

- `iam:ListInstanceProfilesForRole` / `iam:GetInstanceProfile` — the pre-delete
  role read.
- `iam:RemoveRoleFromInstanceProfile` + `iam:DeleteInstanceProfile` on
  Karpenter's **root-path** node instance profile `<cluster>_<hash>`. Karpenter
  (v1) creates it outside the `/eks-fleet/` path, so the path-scoped grant
  didn't cover it; the roles now also scope `instance-profile/<environment>-*`.

A fresh 403 on a destroy action is a missing permission on the vend/hub role —
fix the role and file it, don't reach for the manual workaround as the answer.

### The Residue tofu Doesn't Own

`tofu destroy` tears down what tofu created; Karpenter and EKS leave their own:

- **Karpenter EC2 instances** — terminate by tag `karpenter.sh/nodepool`; they
  block subnet/VPC deletion.
- **Karpenter SQS queue + EventBridge rules**, **EKS CloudWatch log groups** —
  `cloudgov orphans --profile <p>` finds these; reap them.
- **Versioned tfstate bucket** — `DeleteBucket` returns 409 `BucketNotEmpty`
  even when it looks empty. Purge every object *version* and delete marker
  first, then delete the bucket.

### When It's Truly Wedged (external-create-pending)

A Workspace stuck `external-create-pending` blocks both create and delete.
**Never cycle the `provider-opentofu` pod mid-apply** — it orphans the vend
(live AWS, empty S3 state). To clear:

1. Drop the Workspace finalizer so the managed resource deletes.
2. Delete the live AWS resources directly, in dependency order: EKS control
   plane → ENIs / security groups / subnets / VPC → IAM roles + instance
   profiles → CloudWatch log groups.
3. Refresh expired provider credentials through the `aws-creds` secret — not a
   pod restart.

### Close Out

Run `cloudgov orphans --profile <p>` in every touched account until clean.
Confirm zero EKS / NAT / VPC / EC2 / EBS / ELB / EIP before walking away. A
COMPLIANCE-locked S3 bucket (e.g. a Bedrock invocation-log bucket) stays
undeletable until its retention elapses — that's expected; leave it.

---

## RB-008: Retargeting an Account Tree to a Different Region

Moving `live/aws/<account>/<region>/` is mostly mechanical. Three things in it
are not, and none of them is caught by any gate in this repository.

### The directory name is cosmetic — change the local

`live/root.hcl` reads `local.region` out of `region.hcl`. It never looks at the
directory name. So `git mv`-ing the tree and stopping there produces a
repository that reads as retargeted in every diff, every path and every review,
and resolves the old region at plan time.

```bash
# after moving the tree, assert the values actually changed
for f in $(git ls-files 'live/aws/*/*/region.hcl'); do
  printf '%-44s %s\n' "$f" "$(grep -E '^\s*region\s*=' "$f")"
done
```

### Region-bearing values inside opaque strings are outside every gate's reach

A region can be embedded in any string a provider accepts — an ARN, a service
endpoint, an OIDC issuer URL, a bucket name. Nothing here parses inside those:
`check-account-local-deps.py` resolves paths, `tflint` and `checkov` read
resource shapes, and `terragrunt hcl validate --inputs` checks completeness.
None of them reads a region out of the middle of a string.

The one that bit this repo: `org-security` enrolled

    arn:aws:securityhub:us-east-1::standards/aws-foundational-security-best-practices/v/1.0.0

That names a *regional standard*, not a path. Left alone it would have applied
cleanly from a us-east-1 account and enrolled a standard in a region the org SCP
denies — and a successful apply would have looked like proof it was fine.

Do not try to build a gate for this. The set of strings that can carry a region
is not enumerable, and each pass would add whichever form escaped last time.
Grep the old region across the whole tree and read every hit instead:

```bash
git grep -n "<old-region>" -- 'live/**' 'scripts/**' '.github/**' 'docs/**' 'Taskfile.yaml'
```

Expect three categories, and decide each: *stale* (fix), *deliberate policy*
(e.g. an SCP allowlist naming more regions than the estate uses — narrowing it
is a security decision, not part of a move), and *mock values* (cosmetic, but
stale mocks mislead readers).

### Non-deployable trees break silently

`live/aws/reference-adopt/` is excluded from drift and e2e and applies nowhere,
so a stale path in it fails nothing, forever. It exists to be copied — a worked
example pointing at a directory that no longer exists is worse than no example.
Move it with the tree it references, in the same commit.

### Verify

```bash
# every leaf still resolves its includes, dependencies and inputs — no credentials
git ls-files 'live/**/terragrunt.hcl' | while read -r l; do
  ( cd "$(dirname "$l")" && terragrunt hcl validate --inputs ) || echo "FAILED: $l"
done
```

A leaf whose wiring broke in the move cannot pass that.

---

## RB-009: Cluster Alarms

**When:** a cluster's alert topic delivers a notification. `<cluster>-health-critical` entering ALARM is a page, `<cluster>-health-degraded` entering ALARM is a ticket, and either one returning to OK arrives on the info topic.

`<cluster>` is the EKS cluster's name, `<environment>-<cluster_name>` (for example `production-platform`), which is the `cluster` component's `cluster_name` output. Everything below is what `components/aws/observability/` builds for that cluster, in the cluster's account and region. Where a leaf sets `enable_cluster_alarms = false`, none of these alarms exist.

### Where Alerts Go

Only the two composite alarms notify. Each one ORs a set of child alarms that carry no action of their own, so a hard-down cluster pages once rather than once per firing alarm.

| Composite | Rolls up | ALARM goes to | OK goes to |
|-----------|----------|---------------|------------|
| `<cluster>-health-critical` | `api-server-5xx`, `failed-nodes`, and the `fast` and `quick` SLO burn pairs | critical topic | info topic |
| `<cluster>-health-degraded` | `node-cpu-high`, `node-memory-high`, and the `steady` and `slow` SLO burn pairs | warning topic | info topic |

Which topics those are depends on the leaf's `observability_mode`:

- **`create`**, the default: this account's `<cluster>-alerts-critical`, `<cluster>-alerts-warning` and `<cluster>-alerts-info`, encrypted with the `alias/<cluster>-alerts` key. Their ARNs are the `sns_topic_arns` output and the SSM parameters `/eks-agent-platform/<cluster>/observability/alerts_<severity>_topic_arn`. The critical and warning topics page the integration URL in the account's `/eks-agent-platform/<env>/alerts/pager_url` parameter where the leaf names it in `paging_endpoint_parameter`, as staging and production do, and email each address in `alert_email_endpoints`. A leaf that names neither notifies nobody.
- **`adopt`**: the central topics `shared-observability` owns, passed in as `adopt_topic_arns`. Their subscriptions belong to that component.

Prometheus alerts land on the same three topics. Where a leaf turns on `managed-monitoring`'s `amp_alert_rules_enabled` (staging and production), the AMP Alertmanager publishes each alert to the topic its `severity` label names: `warning` to the warning topic, `info` to the info topic, and every other alert to the critical topic, an unlabelled one included.

### Escalation

A page is a message on the critical topic and a ticket is a message on the warning topic. In staging and production both reach the paging service whose integration URL the account's `/eks-agent-platform/<env>/alerts/pager_url` parameter holds ([Alert recipients](operations.md#alert-recipients)). Each message names the topic it came from, so the service can page on one and open a ticket on the other. This repository names no pager, rota or ticket queue: which service that URL belongs to, and whom it pages, is the owner's to set up.

### Dashboard

`<cluster>-overview`, in CloudWatch in the cluster's account and region. The leaf's `dashboard_url` output links to it, and it exists where `enable_dashboard` is on. It reads top to bottom:

1. **SLO**, where the SLO alarms are on: the availability SLI against its objective over 30 days, the error budget remaining, and the 1h and 6h burn rates against the page (14.4x) and ticket (3x) lines.
2. **Errors and traffic**: the API server's error ratio, and its request rate with 5xx.
3. **Latency and load**: API server request duration (p50, p95, p99), and in-flight requests.
4. **Saturation**: node CPU, node memory, and nodes with running pods.
5. **Failure**: failed or not-ready nodes, and node network throughput.

### The Alarms

Every alarm reads the `ContainerInsights` namespace at the `ClusterName` dimension. The `amazon-cloudwatch-observability` EKS add-on publishes those metrics, with enhanced Container Insights on, through its agent: the `cloudwatch-agent` service account in the `amazon-cloudwatch` namespace.

| Alarm | Severity | Fires when | With no data |
|-------|----------|------------|--------------|
| `<cluster>-api-server-5xx` | critical | `apiserver_request_total_5xx`, summed over 5 minutes, exceeds `alarm_config.api_server_error_threshold` (default 5) in 3 consecutive periods | fires |
| `<cluster>-failed-nodes` | critical | `cluster_failed_node_count` exceeds 0 over one `alarm_config.node_not_ready_period` (default 300 seconds) | fires |
| `<cluster>-node-cpu-high` | warning | average `node_cpu_utilization` exceeds `alarm_config.cpu_utilization_threshold` (default 80%) in 3 consecutive 5-minute periods | does not fire |
| `<cluster>-node-memory-high` | warning | average `node_memory_utilization` exceeds `alarm_config.memory_utilization_threshold` (default 80%) in 3 consecutive 5-minute periods | does not fire |
| `<cluster>-slo-burn-<pair>` | critical for `fast` and `quick`, warning for `steady` and `slow` | the API server availability SLO (`slo_availability_objective`, default 0.999 over 30 days) spends its error budget at or above the pair's rate over both of its windows: `fast` 14.4x over 1h and 5m, `quick` 6x over 6h and 30m, `steady` 3x over 1d and 2h, `slow` 1x over 3d and 6h | does not fire |

Each SLO pair is a composite of two window alarms, `<cluster>-slo-burn-<pair>-long` and `<cluster>-slo-burn-<pair>-short`, and fires only while both do. The pairs exist where `enable_slo_alarms` is on as well as `enable_cluster_alarms`.

### First Checks

Start from the alarm's state reason in its CloudWatch history. A reason saying no datapoints were received means the metrics stopped, not the cluster: go to [When the Metrics Stop](#when-the-metrics-stop).

**`api-server-5xx`, and the SLO burn pairs**, which count the same 5xx series:

1. On the dashboard, the error ratio and request rate panels show whether errors rose or traffic fell.
2. `aws eks describe-cluster --name <cluster> --query cluster.health` lists the control-plane issues AWS reports.
3. An admission webhook whose service is down returns errors to every request it intercepts when its `failurePolicy` is `Fail`. List them with `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations` and check the services they name.

**`failed-nodes`:**

1. `kubectl get nodes` for nodes that are not `Ready`, then `kubectl describe node <node>` for the condition behind it: memory, disk or PID pressure, or a network that is not ready.
2. For a node Karpenter launched, `kubectl get nodeclaims` shows a claim that failed to launch or to register.

**`node-cpu-high` and `node-memory-high`:**

1. On the dashboard, whether one node or every node is saturated.
2. Container Insights' pod view of the cluster names the pods using the most CPU or memory. For memory, a pod restarting with `OOMKilled` in `kubectl describe pod` points at its limit or a leak.
3. Whether Karpenter can add capacity: each NodePool's `limits` cap what it launches (`kubectl get nodepools`).

### When the Metrics Stop

`api-server-5xx` and `failed-nodes` treat missing data as breaching, so a cluster that stops publishing pages as critical instead of reading healthy. The agent stops publishing when its nodes are too full to run it, when the add-on rolls back, or when its Pod Identity binding breaks:

1. `aws eks describe-addon --cluster-name <cluster> --addon-name amazon-cloudwatch-observability`: expect `ACTIVE` and no health issues.
2. `kubectl -n amazon-cloudwatch get pods`: the agent runs on every node.
3. `aws eks list-pod-identity-associations --cluster-name <cluster> --namespace amazon-cloudwatch`: the association for `cloudwatch-agent` exists.

Other components' alarms (service quotas, budgets, the break-glass delivery alarm) notify on their own topics and are outside this runbook.

---

## RB-010: Turning On Argo CD Sync Impersonation

`cluster-bootstrap`'s `argocd_sync_impersonation_enabled` sets `application.sync.impersonation.enabled` in `argocd-cm`. Once it is on, Argo CD runs every sync as the ServiceAccount the Application's AppProject names for its destination, and Kubernetes holds every Role and binding a sync writes within that identity's grants. `cluster-bootstrap` writes enforcement (`application.sync.impersonation.enforced`) as `"true"`, so a sync whose project names no matching ServiceAccount fails, rather than running with the controller's own rights.

The switch covers every Application in the cluster. It ships off, and goes on once both conditions below hold.

The switch and eks-gitops' tenant admission rules close different holes, so neither waits for the other:
- **The switch** closes two holes:
  - a tenant granting itself RBAC beyond its tier's `eks-agent-platform-tenant-sync` ClusterRole, which the operator binds its sync identity to (binding itself `edit` or `admin`, say);
  - any Application syncing with Argo CD's own rights.
- **eks-gitops' admission rules** close what RBAC cannot express:
  - egress policies;
  - pods under other ServiceAccounts, and ServiceAccount tokens;
  - RoleBinding subjects;
  - tampering with the operator's policies;
  - Envoy Gateway's proxy labels;
  - the cross-tenant secret store.

  [Tenant Admission Rules](#tenant-admission-rules) below checks them, as a step of its own.

### Before the Switch

**(a) Every AppProject an Application syncs through names an identity.**
- `cluster-bootstrap`'s own projects do, and its tests hold them to it:
  - `platform` names `argocd-sync` for `tenants-*` destinations, then `argocd:argocd-platform-sync` for every other destination;
  - `app-of-apps` names `argocd:argocd-app-of-apps-sync`;
  - `portal-tenants`, on a cluster wired to the tenants repository, names `argocd:argocd-portal-tenants-sync` for `eks-agent-platform` and `eap-tenant-*`.
- The eks-agent-platform operator's per-Platform projects do from the release carrying EAP #409.
- Any other project must name one before the switch.

This lists every project that an Application syncs through and that names no ServiceAccount. Expect nothing:

```bash
comm -12 \
  <(kubectl get appprojects -A -o json \
      | jq -r '.items[] | select((.spec.destinationServiceAccounts // []) | length == 0) | .metadata.name' | sort -u) \
  <(kubectl get applications -A -o jsonpath='{range .items[*]}{.spec.project}{"\n"}{end}' | sort -u)
```

**(b) The operator release carrying EAP #409 has reconciled every Platform.** Each tenant namespace then holds the `argocd-sync` ServiceAccount that the `platform` project's first entry names. This lists every tenant namespace without it. Expect nothing:

```bash
for ns in $(kubectl get namespaces -o name | sed -n 's|^namespace/\(tenants-.*\)$|\1|p'); do
  kubectl -n "$ns" get serviceaccount argocd-sync -o name >/dev/null 2>&1 || echo "$ns"
done
```

The operator's side of this step is in [eks-agent-platform's deploy runbook](https://github.com/nanohype/eks-agent-platform/blob/main/docs/runbooks/deploy-end-to-end.md).

### Turn It On

1. Set `argocd_sync_impersonation_enabled = true` in the environment's `cluster-bootstrap` leaf, through a pull request. On a vended cluster, the fleet root (`fleet/aws/cluster-bootstrap`) takes the same input, from whatever sets its Workspace's variables.
2. Plan it. Expect two creates: argocd-server's impersonate ClusterRole and its binding. Expect one update, to `helm_release.argocd`, whose `argocd-cm` gains `application.sync.impersonation.enabled: "true"`. The update waits for the binding, so argocd-server may impersonate before any sync does.
3. Apply exactly that plan.

### After

Argo CD reads the setting from `argocd-cm` at each sync, so no restart is needed. Each Application's next sync runs as its identity. This lists the syncs that failed, with Argo CD's reason. Expect nothing:

```bash
kubectl get applications -A -o json | jq -r '.items[]
  | select(.status.operationState.phase == "Failed" or .status.operationState.phase == "Error")
  | "\(.metadata.namespace)/\(.metadata.name): \(.status.operationState.message)"'
```

A reason that names impersonation, or a write the API server forbade, means that Application's project entry or its identity's grants are wrong. To turn the switch off, set `argocd_sync_impersonation_enabled = false`, then plan and apply. `argocd-cm` turns impersonation off before argocd-server's grant is removed. Syncs then run with the controller's own rights again. Running workloads are untouched either way.

### Tenant Admission Rules

eks-gitops' tenant admission rules are a step of their own, not a condition of the switch. Run this check whenever eks-gitops ships or changes them, before the switch or after it. A tenant's sync identity holds what its tier's `eks-agent-platform-tenant-sync` ClusterRole grants in its namespace. RBAC cannot narrow a grant by what an object says, so these rules do. They are specified in [EAP's ADR 0003](https://github.com/nanohype/eks-agent-platform/blob/main/docs/adr/0003-threat-model.md#mitigations-checklist-operationalized), under Planned hardening, which is the canonical statement of each one. This step does not restate them; it probes them.

The `aws-secrets-manager` ClusterSecretStore must also serve no tenant namespace, so that no tenant reads another's secrets through it. The cluster tracks eks-gitops' `main` (`gitops_repo_branch`). Until a rule is synced, the hole it closes stays open, whether the switch is on or off.

The rules select a tenant namespace by the labels the operator writes on it, and the `platform` project's first entry selects it by name. This lists every `tenants-*` namespace the rules would not select. Expect nothing:

```bash
kubectl get namespaces -o json | jq -r '.items[]
  | select(.metadata.name | startswith("tenants-"))
  | select(.metadata.labels["app.kubernetes.io/managed-by"] != "eks-agent-platform"
        or .metadata.labels["app.kubernetes.io/component"] != "tenant")
  | .metadata.name'
```

This writes each object the rules refuse into one tenant namespace as a server-side dry run, as you: the API server runs admission and stores nothing. It picks a tenant namespace that holds the operator's `tenant-runtime` ServiceAccount, so until the first Platform has one, this step cannot be shown. Every pod probe satisfies every pod-security rule. Each differs from the control, a pod under `tenant-runtime`, only in what one rule refuses.

Expect the control to be `admitted`. Expect every other line to be `refused`, by an admission webhook naming a tenant rule. If the control is refused, the pod probes prove nothing. If a line is `ADMITTED` or `MISSING`, or a refusal comes from RBAC or a schema error, that rule is not in force and its hole is open. Report it to eks-gitops.

```bash
T=""
for ns in $(kubectl get namespaces -l app.kubernetes.io/managed-by=eks-agent-platform,app.kubernetes.io/component=tenant -o name); do
  ns=${ns#namespace/}
  kubectl -n "$ns" get serviceaccount tenant-runtime -o name >/dev/null 2>&1 && { T=$ns; break; }
done
echo "probing in ${T:?no tenant namespace with a tenant-runtime ServiceAccount yet}"
PLATFORM=$(kubectl get namespace "$T" -o jsonpath='{.metadata.labels.agents\.nanohype\.dev/platform}')
said() {  # $1 says what is probed; the rest is the command, run as a server-side dry run
  local what=$1; shift
  if out=$("$@" --dry-run=server 2>&1); then echo "ADMITTED  $what"
  else printf 'refused   %s\n          %s\n' "$what" "$out"; fi
}
probe() { said "$1" kubectl -n "$T" create -f -; }  # the object on stdin
pod() {  # $1 its name, $2 its labels, $3 its ServiceAccount; every pod-security rule admits the rest
  cat <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, labels: $2}
spec:
  serviceAccountName: $3
  securityContext: {runAsNonRoot: true, runAsUser: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: registry.k8s.io/pause:3.10
      securityContext: {runAsNonRoot: true, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {cpu: 10m, memory: 16Mi}}
EOF
}
proxy='{app.kubernetes.io/name: envoy, app.kubernetes.io/component: proxy, app.kubernetes.io/managed-by: envoy-gateway}'

probe "a NetworkPolicy that declares egress" <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: rb010-egress}
spec: {podSelector: {}, policyTypes: [Egress], egress: [{}]}
EOF
probe "a CiliumNetworkPolicy" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: rb010-cilium}
spec: {endpointSelector: {}, egress: [{toEntities: [world]}]}
EOF
P=$(kubectl -n "$T" get networkpolicies -o json | jq -r '[.items[]
  | select((.spec.policyTypes // []) | index("Egress")) | .metadata.name][0] // empty')
if [ -z "$P" ]; then echo "MISSING   no egress NetworkPolicy of the operator's in $T"; else
  said "an update of the operator's $P" kubectl -n "$T" label networkpolicy "$P" rb010-probe=1
  said "a delete of the operator's $P" kubectl -n "$T" delete networkpolicy "$P"
fi
probe "a ServiceAccount-token Secret" <<'EOF'
apiVersion: v1
kind: Secret
type: kubernetes.io/service-account-token
metadata: {name: rb010-token, annotations: {kubernetes.io/service-account.name: argocd-sync}}
EOF
probe "a RoleBinding to a User" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rb010-user-subject}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: User, name: rb010-probe}]
EOF
probe "a RoleBinding to a Group other than system:serviceaccounts:$T" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rb010-group-subject}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: "system:authenticated"}]
EOF
probe "a RoleBinding to another namespace's ServiceAccount" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rb010-foreign-subject}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{kind: ServiceAccount, name: default, namespace: default}]
EOF
if out=$(pod rb010-control '{}' tenant-runtime | kubectl -n "$T" create -f - --dry-run=server 2>&1); then
  echo "admitted  the control: a pod under tenant-runtime"
else printf 'REFUSED   the control: a pod under tenant-runtime\n          %s\n' "$out"; fi
pod rb010-sync-identity '{}' argocd-sync | probe "a pod under argocd-sync"
pod rb010-gateway-identity '{}' "${PLATFORM:?no agents.nanohype.dev/platform label on $T}-gateway" \
  | probe "a pod under $PLATFORM-gateway"
pod rb010-proxy-labels "$proxy" tenant-runtime | probe "a pod under tenant-runtime carrying Envoy Gateway's proxy labels"
```

The ClusterSecretStore is read, not probed: External Secrets checks a store's conditions when it reconciles, not at admission. Expect conditions that no tenant namespace meets, such as a `namespaceSelector` that excludes `app.kubernetes.io/component=tenant`, or `namespaces`/`namespaceRegexes` that name no `tenants-*`. `"none"` means every namespace may read through it. Report it to eks-gitops.

```bash
kubectl get clustersecretstore aws-secrets-manager -o json | jq '.spec.conditions // "none"'
```
