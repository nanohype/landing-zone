#!/usr/bin/env bash
#
# Manual end-to-end validation of the nanohype stack on a REAL AWS account:
# provision the substrate, install the operator, deploy one tenant through
# GitOps, install a service and an agent from the nanohype catalog, assert that
# both answer and that the platform guardrail holds the agent, assert tenant-role
# conformance + cloudgov, then tear everything down.
#
# Triggered BY HAND ONLY (task e2e / the workflow_dispatch button) — never on a
# schedule — because each run provisions real, billable AWS (EKS + NAT +
# Graviton nodes, roughly $0.60-1.20 for a 60-90 min run). Teardown runs from
# an EXIT trap, set once every check before the first apply has passed: a run
# refused by one of them destroys no infrastructure, and a failing step or Ctrl-C
# after them still tears everything down. The teardown's zero-billable check
# fails the run and names anything left billing. A trap does
# not outlast its process: a workflow run cancelled or stopped by its timeout is
# killed long before a teardown this size finishes, so check the account after
# one. The run therefore keeps its own clock: at WORK_ENDS it stops waiting and
# applying, fails, and tears down in the time that is left.
#
# Prereqs: AWS creds for the target account (AWS_PROFILE or CI OIDC), Bedrock
# Claude access in the region, kubectl/helm/terragrunt/tofu/jq/go, node/npm, a
# docker that builds linux/arm64 (QEMU on an amd64 machine), the sibling
# eks-agent-platform + cloudgov repos on disk, git auth to push to the tenants
# repo (SSH key locally; a token-credential helper in CI), and the operator
# release published to ghcr (the GitOps install pulls it).
#
set -euo pipefail

# kubectl's default request timeout is unbounded, and this script makes ~45 calls
# — three of them inside teardown(), the path that exists to stop billing. Asking
# 45 call sites each to remember a flag is how 38 of them came not to have one,
# so the binary is wrapped once instead: a call that forgets is impossible, and a
# call added later inherits the deadline without anyone noticing it needed to.
#
# The wrapper's flag goes FIRST, so a call site that needs a longer deadline
# passes its own and wins — pflag takes the last occurrence.
kubectl() { command kubectl --request-timeout="${KUBECTL_REQUEST_TIMEOUT:-60s}" "$@"; }

# --- config (env-overridable; defaults target the cheap development tree) -----------
: "${E2E_ACCOUNT_ID:?set E2E_ACCOUNT_ID (the real 12-digit AWS account)}"
REGION="${E2E_REGION:-us-east-1}"
ENVIRONMENT="${E2E_ENV:-development}"
ACCOUNT_DIR="${E2E_ACCOUNT_DIR:-workload-development}"
CLUSTER="${E2E_CLUSTER:-development-platform}"
TENANT="${E2E_TENANT:-e2e-smoke}"
TENANTS_REPO="${E2E_TENANTS_REPO:-git@github.com:nanohype/tenants.git}"
# The tenant map tenant-substrate reads. Tracked, and rewritten for the duration
# of this run — see the preflight refusal and the teardown restore.
TENANTS_MAP_REL="live/aws/$ACCOUNT_DIR/$REGION/$ENVIRONMENT/tenant-substrate/tenants.generated.json"
# Only when AWS_PROFILE is UNSET (local runs), fall back to the documented
# workload-<env> SSO profile name — which is what ACCOUNT_DIR already holds. In CI
# it's set empty so the OIDC env credentials are used instead of a named profile.
AWS_PROFILE="${AWS_PROFILE-$ACCOUNT_DIR}"
if [ -n "$AWS_PROFILE" ]; then export AWS_PROFILE; else unset AWS_PROFILE; fi
export AWS_REGION="$REGION"
LZ_DIR="$(cd "$(dirname "$0")/.." && pwd)"
EAP_DIR="${E2E_EKS_AGENT_PLATFORM_DIR:-$(cd "$LZ_DIR/../eks-agent-platform" 2>/dev/null && pwd || echo /nonexistent)}"
CLOUDGOV_DIR="${E2E_CLOUDGOV_DIR:-$(cd "$LZ_DIR/../cloudgov" 2>/dev/null && pwd || echo /nonexistent)}"
BASE="$LZ_DIR/live/aws/$ACCOUNT_DIR/$REGION/$ENVIRONMENT"
WORK="$(mktemp -d)"
# Until the teardown trap replaces it, an exit removes the work directory alone.
trap 'rm -rf "$WORK"' EXIT
# The run's own kubeconfig, which only `aws eks update-kubeconfig --name $CLUSTER`
# writes. The teardown deletes every Platform on the cluster kubectl points at,
# so kubectl must have no way to reach the caller's current context.
export KUBECONFIG="$WORK/kubeconfig"
TENANTS_MAP="$LZ_DIR/$TENANTS_MAP_REL"
RESULT="FAILED"

# The catalog the service and the agent are scaffolded from, at one tag. The CLI is
# the npm release of the same version.
CATALOG_REPO="https://github.com/nanohype/nanohype.git"
CATALOG_REF="${E2E_CATALOG_REF:-cli-v0.2.0}"
SERVICE="e2e-service"
AGENT="e2e-agent"
# One repository for the run's two images, tagged `service` and `agent`. The
# teardown deletes it with both, and the name is this run's alone.
ECR_REPO="$CLUSTER-e2e"
ECR_HOST="$E2E_ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
BUILD_PID=""

# e2e.yml's job is killed at RUN_MINUTES, counted from E2E_STARTED_AT, which the
# workflow sets to the job's start. TEARDOWN_MINUTES of them are kept for the
# teardown: an EKS cluster takes 10 to 15 to delete, and the kubectl deletes ahead
# of it may take 7. Nothing is applied or waited for past WORK_ENDS.
RUN_MINUTES="${E2E_RUN_MINUTES:-90}"
TEARDOWN_MINUTES=32
RUN_STARTED="${E2E_STARTED_AT:-$(date +%s)}"
WORK_ENDS=$((RUN_STARTED + (RUN_MINUTES - TEARDOWN_MINUTES) * 60))

log() { echo -e "\n\033[1;36m=== $* ===\033[0m"; }
die() { echo -e "\033[1;31mFATAL: $*\033[0m" >&2; exit 1; }
# Every terragrunt call here runs unattended (in e2e.yml, and from `task e2e`,
# which nobody sits through prompt by prompt). TG_NON_INTERACTIVE answers
# terragrunt's own prompts; TF_INPUT=false is tofu's -input=false for every
# tofu command terragrunt runs, its automatic `tofu init` included, so a
# backend or variable needing a value fails the step at once instead of
# waiting at "Enter a value:".
#
# An apply also ends at WORK_ENDS. It is interrupted rather than killed, so tofu
# writes what it created to state and the teardown can destroy it. --foreground
# signals terragrunt alone, which passes one interrupt on after 15 seconds and
# kills tofu 15 seconds after that. Signalled as a group, tofu would get a second
# interrupt, which makes it quit without writing its state.
tg() {
  local limit=0
  if [ "$2" = apply ]; then
    limit=$(cap 86400)
    [ "$limit" -gt 0 ] || die "no time left to apply $1 and still tear down"
  fi
  ( cd "$BASE/$1" && TG_NON_INTERACTIVE=true TF_INPUT=false \
    python3 "$LZ_DIR/scripts/deadline.py" -v --foreground -s INT "$limit" terragrunt "${@:2}" )
}

# The given number of seconds, or what is left until WORK_ENDS if that is less.
cap() {
  local left=$((WORK_ENDS - $(date +%s)))
  [ "$left" -gt 0 ] || left=0
  if [ "$left" -lt "$1" ]; then echo "$left"; else echo "$1"; fi
}

# Clear a stale Terragrunt/S3 state lock for a component. An interrupted run
# (Ctrl-C, killed mid-apply) leaves a .tflock that blocks the next apply/destroy.
# Key mirrors root.hcl: <env>/<path_relative_to_include>/terraform.tfstate.tflock.
clear_lock() {
  aws s3api delete-object --bucket "${E2E_ACCOUNT_ID}-${REGION}-tfstate" \
    --key "${ENVIRONMENT}/aws/${ACCOUNT_DIR}/${REGION}/${ENVIRONMENT}/$1/terraform.tfstate.tflock" \
    2>/dev/null && echo "  cleared stale state lock for $1" || true
}

# Reap cluster-owned AWS resources Terraform doesn't track — they linger as cost
# or collide with a re-apply. All scoped STRICTLY to THIS cluster's tag/name.
reap_cluster_orphans() {
  # EKS control-plane log group (collides with a fresh apply; not billable).
  aws logs delete-log-group --log-group-name "/aws/eks/$CLUSTER/cluster" --region "$REGION" 2>/dev/null || true
  # CSI-provisioned EBS volumes + their snapshots (loki/tempo/prometheus addons),
  # by the same script destroy.yml runs: it refuses while the cluster still
  # exists, which a failed cluster destroy leaves, and the zero-billable check
  # below then reports the volumes.
  python3 "$LZ_DIR/scripts/reap-cluster-volumes.py" --cluster "$CLUSTER" --region "$REGION" ||
    echo "  the EBS volume and snapshot reap did not finish (above)"
  # Cluster KMS secrets-encryption key — lingers ENABLED (~$1/mo) after destroy;
  # schedule it for deletion (7-day minimum window) + drop the alias.
  local kid
  kid=$(aws kms describe-key --region "$REGION" --key-id "alias/eks/$CLUSTER" --query 'KeyMetadata.KeyId' --output text 2>/dev/null || true)
  if [ -n "$kid" ] && [ "$kid" != "None" ]; then
    aws kms schedule-key-deletion --region "$REGION" --key-id "$kid" --pending-window-in-days 7 2>/dev/null && echo "  scheduled KMS key $kid for deletion" || true
    aws kms delete-alias --region "$REGION" --alias-name "alias/eks/$CLUSTER" 2>/dev/null || true
  fi
  # Second pass over the operator-minted roles, for anything the destroys
  # themselves surfaced. The pass that matters for agent-iam runs earlier — see
  # reap_operator_roles.
  reap_operator_roles
}

# Roles the operator minted at runtime, for EVERY Platform on this cluster.
#
# Called TWICE, and both calls matter.
#
# Before the destroy loop, because agent-iam is IN that loop: the tenant-baseline
# managed policy cannot be deleted while any role still has it attached, so one
# surviving role fails that destroy and everything below it in the reverse order
# stays standing. A sweep that only runs afterwards reaps the blocker after the
# destroy it would have unblocked has already failed. It also catches roles left
# by an EARLIER run, whose Platform CRs no longer exist for a finalizer to act on.
#
# And after, for anything the destroys themselves surfaced.
#
# Enumerated from IAM rather than reconstructed from a name, in the two places
# the operator mints them:
#
#   - <cluster>-<platform>-tenant under /eks-agent-platform/tenants/. Listing
#     /eks-agent-platform/ and filtering on this cluster's prefix finds them,
#     and any other kind the operator puts under that path.
#   - <cluster>-<platform>-session at the root path, agent-iam's
#     platform_session_role_arn. Terraform's own roles for this cluster sit
#     there too, so that listing is held to the -session suffix, the one name
#     agent-iam lets the operator manage at the root path.
#
# A constructed name was wrong twice over: it built <environment>-<tenant>-tenant
# against an operator that writes <cluster>-<platform>-tenant, so it had never
# matched anything — and a fallback that silently matches nothing is
# indistinguishable from one with nothing to do.
#
# This is the fallback, not the mechanism. Deleting the Platform CR while the
# operator still runs is what reaps a tenant identity properly, because the
# operator also removes the Pod Identity association and the scoped policies it
# generated. This exists for when the operator is already gone.
#
# The operator's own role is excluded: agent-iam created it and terraform
# destroys it, so reaping it here would only race that.
reap_operator_roles() {
  local operator_role="$CLUSTER-agent-platform-operator" r p ip
  for r in $(aws iam list-roles --path-prefix /eks-agent-platform/ \
      --query "Roles[?starts_with(RoleName, '$CLUSTER-')].RoleName" --output text 2>/dev/null) \
    $(aws iam list-roles \
      --query "Roles[?Path == '/' && starts_with(RoleName, '$CLUSTER-') && ends_with(RoleName, '-session')].RoleName" \
      --output text 2>/dev/null); do
    [ "$r" = "$operator_role" ] && continue
    for p in $(aws iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
      aws iam detach-role-policy --role-name "$r" --policy-arn "$p" 2>/dev/null || true
    done
    for ip in $(aws iam list-role-policies --role-name "$r" --query 'PolicyNames' --output text 2>/dev/null); do
      aws iam delete-role-policy --role-name "$r" --policy-name "$ip" 2>/dev/null || true
    done
    aws iam delete-role --role-name "$r" 2>/dev/null && echo "  reaped operator-minted role $r" || true
  done
}

# Orphaned EKS security groups + available ENIs (created by the cluster, outside
# Terraform state) block the VPC destroy. Revoke SG rules to break cross-refs,
# then delete. Scoped to THIS cluster's tag.
reap_vpc_blockers() {
  local eni sg ing egr
  for eni in $(aws ec2 describe-network-interfaces --region "$REGION" --filters "Name=tag-key,Values=kubernetes.io/cluster/$CLUSTER" Name=status,Values=available --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null); do
    aws ec2 delete-network-interface --region "$REGION" --network-interface-id "$eni" 2>/dev/null && echo "  reaped ENI $eni" || true
  done
  for sg in $(aws ec2 describe-security-groups --region "$REGION" --filters "Name=tag-key,Values=kubernetes.io/cluster/$CLUSTER" --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null); do
    ing=$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null)
    [ -n "$ing" ] && [ "$ing" != "[]" ] && aws ec2 revoke-security-group-ingress --region "$REGION" --group-id "$sg" --ip-permissions "$ing" >/dev/null 2>&1 || true
    egr=$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$sg" --query 'SecurityGroups[0].IpPermissionsEgress' --output json 2>/dev/null)
    [ -n "$egr" ] && [ "$egr" != "[]" ] && aws ec2 revoke-security-group-egress --region "$REGION" --group-id "$sg" --ip-permissions "$egr" >/dev/null 2>&1 || true
    aws ec2 delete-security-group --region "$REGION" --group-id "$sg" 2>/dev/null && echo "  reaped security group $sg" || true
  done
}

# Wait until a Deployment exists and is Available.
#
# Bounded on wall clock, not an iteration count. `kubectl wait` burns up to its
# own --timeout before the sleep, so counting iterations bounds at roughly DOUBLE
# the stated seconds whenever the Deployment exists but is not Available, and
# stays honest when it does not exist, because the `get` fails fast. The error is
# therefore not a constant offset: the timeout stretches furthest in the
# half-working case, which is the one a bounded wait is for.
wait_avail() {
  local ns=$1 dep=$2 to start=$SECONDS
  to=$(cap "${3:-300}")
  while [ $((SECONDS - start)) -lt "$to" ]; do
    if kubectl -n "$ns" get deploy "$dep" >/dev/null 2>&1 &&
      kubectl -n "$ns" wait --for=condition=Available "deploy/$dep" --timeout=5s >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Every Platform that is not Ready, one "<namespace>/<name> <phase>" a line, and
# nothing once they all are.
#
# The tenant is not the only one: eks-gitops installs Platforms through its
# agent-platform Application (`ops`), which syncs after the operator. One that has
# not been created yet is in no list of Platforms, so the names that Application
# declares are held against the ones the cluster has. A read that fails is a line
# too, because an empty answer means every Platform is Ready.
platforms_pending() {
  local declared live
  declared=$(kubectl -n argocd get application agent-platform -o json 2>/dev/null |
    jq -r '.status.resources[]? | select(.kind == "Platform") | "\(.namespace)/\(.name)"' 2>/dev/null) || declared=""
  [ -n "$declared" ] || { echo "argocd/agent-platform lists no Platform yet"; return 0; }
  live=$(kubectl get platforms.platform.nanohype.dev -A -o json 2>/dev/null |
    jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name) \(.status.phase // "<no phase>")"' 2>/dev/null) ||
    { echo "the cluster's Platforms could not be listed"; return 0; }
  printf '%s\n' "$declared" | while read -r name; do
    printf '%s\n' "$live" | grep -qF "$name " || echo "$name <absent>"
  done
  printf '%s\n' "$live" | awk 'NF && $2 != "Ready"'
}

# Wait until every Platform on the cluster is Ready.
wait_platforms() {
  local to start=$SECONDS next=0 elapsed=0 pending=""
  to=$(cap "$1")
  while [ $((SECONDS - start)) -lt "$to" ]; do
    pending=$(platforms_pending)
    [ -z "$pending" ] && return 0
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$next" ]; then
      echo "  ...${elapsed}s: not Ready yet: $(printf '%s' "$pending" | tr '\n' ',')"
      next=$((elapsed + 60))
    fi
    sleep 10
  done
  echo "  not Ready after ${to}s:" >&2
  printf '%s\n' "$pending" | sed 's/^/    /' >&2
  return 1
}

# Run a command without the run's credentials. Scaffolding and `npm install` run
# packages from npm, which have no use for an AWS session or a GitHub token.
without_credentials() {
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE \
    -u GITHUB_TOKEN -u GH_TOKEN npm_config_ignore_scripts=true "$@"
}

# Scaffold from the checkout. Without --local the CLI reads the catalog through
# GitHub's API, which soon refuses a caller with no token.
scaffold() {
  without_credentials python3 "$LZ_DIR/scripts/deadline.py" 180 \
    npx --yes "nanohype@${CATALOG_REF#cli-v}" scaffold "$@" --local "$WORK/catalog"
}

# The service and the agent, each with the platform.yaml and chart the catalog
# gives it, in $WORK/$SERVICE and $WORK/$AGENT.
scaffold_tenants() {
  python3 "$LZ_DIR/scripts/deadline.py" 120 git clone -q --depth 1 --branch "$CATALOG_REF" "$CATALOG_REPO" "$WORK/catalog"
  scaffold ts-service --var ProjectName="$SERVICE" -o "$WORK/$SERVICE"
  scaffold k8s-app-tenant --var AppName="$SERVICE" --var AppMetric=http --var Tenant="$SERVICE" \
    --var Image="$ECR_HOST/$ECR_REPO" --var ChartPath=infra/chart -o "$WORK/$SERVICE/infra"
  scaffold --composite proof-of-concept --var ProjectName="$AGENT" \
    --var Image="$ECR_HOST/$ECR_REPO" -o "$WORK/$AGENT"
  local app f
  for app in "$SERVICE" "$AGENT"; do
    # The CLI only warns when a composite's template does not render.
    for f in Dockerfile infra/platform.yaml "infra/chart/values-$ENVIRONMENT.yaml"; do
      [ -f "$WORK/$app/$f" ] || die "the catalog at $CATALOG_REF gave $app no $f"
    done
    # The Dockerfile installs with `npm ci`, which needs the lock file the
    # template's own post-scaffold `npm install` writes.
    ( cd "$WORK/$app" && without_credentials python3 "$LZ_DIR/scripts/deadline.py" 180 \
      npm install --package-lock-only --no-audit --no-fund --loglevel=error )
  done
}

# Refuse unless this account can already use every model the agent's gateway names.
#
# The first call to a model subscribes the account through AWS Marketplace, which
# takes rights the agent's tenant role does not have. In an account that has never
# used the model, the run would learn that at its first question, most of an hour
# in. It only reads: subscribing changes the account, so that is the owner's to do.
# A good answer is necessary and not sufficient, since AWS can still refuse a call.
require_models() {
  local models model state
  models=$(sed -nE 's/^ *modelId: *"?([^" #]+).*/\1/p' "$WORK/$AGENT/infra/platform.yaml")
  [ -n "$models" ] || die "$AGENT's platform.yaml names no modelId, so there is no model to check"
  for model in $models; do
    # An inference profile is the model's id behind a geography. The API takes the
    # model's id alone.
    model=$(printf '%s' "$model" | sed -E 's/^(us|us-gov|eu|apac|jp|au|ca|global)\.//')
    state=$(aws bedrock get-foundation-model-availability --region "$REGION" --model-id "$model" \
      --query '[agreementAvailability.status, authorizationStatus, entitlementAvailability, regionAvailability]' \
      --output text 2>&1) ||
      die "could not tell whether this account can use $model — refusing to start: $(printf '%s' "$state" | tail -1)"
    state=$(printf '%s' "$state" | tr '\t' ' ')
    case "$state" in
      "AVAILABLE AUTHORIZED AVAILABLE AVAILABLE") echo "  this account can use $model in $REGION" ;;
      PENDING\ *) die "this account's agreement for $model is still pending. Start the run again once it is AVAILABLE." ;;
      NOT_AVAILABLE\ *)
        die "this account has no agreement for $model. Someone with AWS Marketplace rights calls the model once in this account and in $REGION; then the run can start again."
        ;;
      *AVAILABLE*AVAILABLE*)
        die "this account cannot use $model in $REGION (agreement, authorization, entitlement, region: $state). Calling the model once is not known to fix this; ask AWS Support."
        ;;
      *) die "could not tell whether this account can use $model — refusing to start: the answer was '$state'" ;;
    esac
  done
}

# Both images, for the nodes' architecture, into the local docker.
build_images() {
  local limit
  limit=$(cap 900)
  python3 "$LZ_DIR/scripts/deadline.py" "$limit" docker build --platform linux/arm64 \
    -t "$ECR_HOST/$ECR_REPO:service" "$WORK/$SERVICE" &&
    python3 "$LZ_DIR/scripts/deadline.py" "$limit" docker build --platform linux/arm64 \
      -t "$ECR_HOST/$ECR_REPO:agent" "$WORK/$AGENT"
}

# Wait for the build, then push to the run's own repository.
push_images() {
  local tag
  wait "$BUILD_PID" || { BUILD_PID=""; tail -60 "$WORK/images.log" >&2; die "the images did not build (above)"; }
  BUILD_PID=""
  # A run that was cut off may have left the repository.
  aws ecr describe-repositories --region "$REGION" --repository-names "$ECR_REPO" >/dev/null 2>&1 ||
    aws ecr create-repository --region "$REGION" --repository-name "$ECR_REPO" \
      --tags Key=Project,Value=landing-zone "Key=Environment,Value=$ENVIRONMENT" >/dev/null
  aws ecr get-login-password --region "$REGION" |
    python3 "$LZ_DIR/scripts/deadline.py" 60 docker login --username AWS --password-stdin "$ECR_HOST" >/dev/null
  for tag in service agent; do
    python3 "$LZ_DIR/scripts/deadline.py" 300 docker push -q "$ECR_HOST/$ECR_REPO:$tag"
  done
}

# Install one app's chart into the namespace the operator made for its Platform.
# The dashboard is a kind only a cluster with the grafana-operator knows, and this
# run applies no managed-monitoring for it to reach.
install_chart() {
  local app=$1 tag=$2 chart="$WORK/$1/infra/chart"
  helm upgrade --install "$app" "$chart" -n "tenants-$app" -f "$chart/values-$ENVIRONMENT.yaml" \
    --set image.tag="$tag" --set grafanaDashboard.enabled=false --wait --timeout "$(cap 300)s" ||
    { dump_app_diag "$app"; die "$app did not roll out"; }
}

# Wait until the agent's gateway is Ready and reports that every route carries the
# guardrail. True can still turn False: the operator reads the guardrail
# agent-iam publishes again every five minutes. A Ready gateway without the
# condition is an operator that does not know it, and no wait changes that.
wait_guardrail() {
  local to start=$SECONDS next=0 elapsed=0 state=""
  to=$(cap 600)
  while [ $((SECONDS - start)) -lt "$to" ]; do
    state=$(kubectl -n eks-agent-platform get modelgateway "$AGENT" -o json 2>/dev/null |
      jq -r '"\(.status.phase // "<no phase>") \((.status.conditions[]? | select(.type == "GuardrailUnenforced") | .status) // "<absent>")"' 2>/dev/null) || state=""
    case "$state" in
      "Ready False") return 0 ;;
      "Ready <absent>")
        echo "  the gateway is Ready and has no GuardrailUnenforced condition: this operator is older than 0.8.0" >&2
        return 1
        ;;
    esac
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$next" ]; then
      echo "  ...${elapsed}s: gateway phase and GuardrailUnenforced: ${state:-<absent>}"
      next=$((elapsed + 60))
    fi
    sleep 10
  done
  echo "  last seen, gateway phase and GuardrailUnenforced: ${state:-<absent>}" >&2
  return 1
}

# One HTTP request to an app through its Service: call <app> <path> [curl args].
# Sets HTTP_STATUS and HTTP_BODY. A port-forward, because the tenant network
# policies refuse a client pod and the control plane may not reach the app's port.
# It bypasses the kubectl wrapper, whose --request-timeout is for short calls;
# deadline.py bounds it instead.
call() {
  local app=$1 path=$2 log="$WORK/forward.log" pid port="" i
  shift 2
  HTTP_STATUS=000 HTTP_BODY=""
  : >"$log"
  python3 "$LZ_DIR/scripts/deadline.py" 240 kubectl -n "tenants-$app" port-forward "svc/$app" :8080 >"$log" 2>&1 &
  pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log" | head -1)
    [ -n "$port" ] && break
    sleep 1
  done
  if [ -n "$port" ]; then
    : >"$WORK/body"
    HTTP_STATUS=$(curl -sS --max-time 180 -o "$WORK/body" -w '%{http_code}' "$@" "http://127.0.0.1:$port$path") || HTTP_STATUS=000
    HTTP_BODY=$(cat "$WORK/body")
  else
    echo "  port-forward to $app gave no port after ${i}s: $(tail -1 "$log")" >&2
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# POST a question to the agent until it answers 200, for up to three minutes: the
# first model call can come before the gateway's IAM binding has settled. Only the
# status is retried, never the content of an answer.
ask() {
  local question=$1 to start=$SECONDS
  to=$(cap 180)
  while :; do
    call "$AGENT" /api/ask -X POST -H 'content-type: application/json' \
      --data "$(jq -cn --arg input "$question" '{input: $input}')"
    [ "$HTTP_STATUS" = 200 ] && return 0
    [ $((SECONDS - start)) -lt "$to" ] || return 1
    echo "  POST /api/ask answered $HTTP_STATUS: ${HTTP_BODY:0:200}"
    sleep 10
  done
}

# What explains an app that does not answer, before the teardown deletes it.
dump_app_diag() {
  local app=$1
  echo "::group::DIAGNOSTICS ($app)"
  kubectl -n "tenants-$app" get pods,svc,events 2>&1 | tail -40
  echo "--- $app logs ---"; kubectl -n "tenants-$app" logs "deploy/$app" --tail=40 2>&1
  echo "--- modelgateway/$app ---"; kubectl -n eks-agent-platform describe modelgateway "$app" 2>&1 | tail -40
  echo "::endgroup::"
}

# Dump the tenant pipeline state when the Platform never reaches Ready — pins the
# cause (ArgoCD didn't apply the commit vs the operator didn't reconcile) before
# teardown destroys the evidence.
dump_diag() {
  echo "::group::DIAGNOSTICS (Platform not Ready)"
  echo "--- platforms (all namespaces) ---"; kubectl get platform -A 2>&1 | tail -20
  echo "--- describe platform/$TENANT ---"; kubectl describe platform "$TENANT" -n eks-agent-platform 2>&1 | tail -45
  echo "--- argocd applications ---"; kubectl get applications -n argocd 2>&1 | tail -25
  echo "--- describe application/portal-tenants-$CLUSTER ---"; kubectl describe application "portal-tenants-$CLUSTER" -n argocd 2>&1 | tail -50
  echo "--- argocd repo credential present? ---"; kubectl get secret -n argocd -l argocd.argoproj.io/secret-type=repository -o custom-columns=NAME:.metadata.name,TYPE:.type 2>&1
  echo "--- applicationset/portal-tenants status ---"; kubectl describe applicationset portal-tenants -n argocd 2>&1 | tail -30
  echo "--- operator logs ---"; kubectl logs -n eks-agent-platform deploy/eks-agent-platform-operator --tail=50 2>&1
  echo "::endgroup::"
}

# Dump the GitOps operator-install chain when the Deployment never goes Available:
# in-cluster secret (the AppSet generator inputs) -> addons-agent-operator AppSet
# -> eks-agent-platform-operator Application -> Deployment/pods -> webhook cert.
dump_operator_diag() {
  echo "::group::DIAGNOSTICS (operator GitOps install)"
  echo "--- in-cluster secret labels + annotations (AppSet generator inputs) ---"
  kubectl -n argocd get secret in-cluster -o jsonpath='labels={.metadata.labels}{"\n"}annotations={.metadata.annotations}{"\n"}' 2>&1
  echo ""; echo "--- argocd applications ---"; kubectl -n argocd get applications 2>&1 | tail -30
  echo "--- describe application/eks-agent-platform-operator ---"; kubectl -n argocd describe application eks-agent-platform-operator 2>&1 | tail -55
  echo "--- applicationset/addons-agent-operator status ---"; kubectl -n argocd describe applicationset addons-agent-operator 2>&1 | grep -A20 -iE "conditions|events" | tail -25
  echo "--- eks-agent-platform ns (deploy/pods/cert) + clusterissuers ---"; kubectl -n eks-agent-platform get deploy,pods,certificate 2>&1; kubectl get clusterissuer 2>&1 | tail -5
  echo "--- pod events ---"; kubectl -n eks-agent-platform describe pods 2>&1 | grep -A25 "Events:" | tail -30
  echo "--- operator logs ---"; kubectl -n eks-agent-platform logs deploy/eks-agent-platform-operator --tail=40 2>&1 | tail -40
  echo "::endgroup::"
}

# Capture why the cluster is unhappy, BEFORE the teardown deletes the evidence.
#
# There is a dump_operator_diag for the operator phase and nothing for the phases
# before it, so a failure in the cluster apply destroys the only thing that could
# explain it. That is what happened to the aws-ebs-csi-driver addon timing out at
# 20m in CREATING: by the time anyone could look, the control plane was already
# being deleted and the three questions that would separate a Pod Identity race
# from a scheduling problem — node conditions, which pods are not Running, and
# what the events say — were unanswerable.
#
# Everything here is best-effort and time-boxed. Diagnostics must never be able to
# delay a teardown that exists to stop spend, so every call carries a timeout and
# a `|| true`, and the whole thing returns 0 if the cluster is already gone.
dump_cluster_diag() {
  aws eks describe-cluster --name "$CLUSTER" --region "$REGION" >/dev/null 2>&1 || return 0
  log "CLUSTER DIAGNOSTICS (captured before teardown)"
  local a
  for a in $(aws eks list-addons --cluster-name "$CLUSTER" --region "$REGION" --query 'addons' --output text 2>/dev/null); do
    echo "  addon $a:"
    aws eks describe-addon --cluster-name "$CLUSTER" --addon-name "$a" --region "$REGION" \
      --query 'addon.{status:status,health:health.issues}' --output json 2>/dev/null | sed 's/^/    /'
  done
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null 2>&1 || return 0
  # Probe once before asking three questions. A private-endpoint cluster answers
  # the AWS control-plane calls above and none of the kubectl ones, and each
  # failure prints five identical resolver errors — fifteen lines of noise shaped
  # like data, which is the defect this function exists to catch. Say what is
  # wrong instead, and say it once.
  if ! kubectl version -o json --request-timeout=15s >/dev/null 2>&1; then
    echo "  kubectl: cannot reach the API endpoint from here."
    echo "    endpointPublicAccess=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
      --query 'cluster.resourcesVpcConfig.endpointPublicAccess' --output text 2>/dev/null)," \
      "publicAccessCidrs=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text 2>/dev/null)"
    echo "    Node, pod and event state are unavailable — they need in-cluster reach."
    return 0
  fi
  echo "  nodes:"; kubectl get nodes -o wide --request-timeout=20s 2>&1 | sed 's/^/    /' | head -12
  # NOT `--field-selector=status.phase!=Running`. A CrashLoopBackOff pod is phase
  # Running, so that selector cannot see the single state this function most needs
  # to report — it printed "No resources found" on a cluster where both
  # ebs-csi-controller replicas had all six containers restarting, and only the
  # event stream gave it away. Select on container readiness and restarts instead,
  # which is what "unhealthy" actually means here.
  echo "  pods unhealthy (not-ready containers or restarts):"
  kubectl get pods -A --no-headers --request-timeout=20s 2>/dev/null |
    awk '{split($3,r,"/"); if ($4 != "Running" || r[1] != r[2] || $5+0 > 0) print}' |
    sed 's/^/    /' | head -25
  # The logs are the point. Everything above says a container is failing; only this
  # says why. --previous reads the crashed instance rather than the one currently
  # starting, which is the copy that holds the error.
  echo "  logs from restarting containers:"
  kubectl get pods -A --no-headers --request-timeout=20s 2>/dev/null |
    awk '$5+0 > 0 {print $1, $2}' | head -4 |
    while read -r ns pod; do
      for c in $(kubectl get pod "$pod" -n "$ns" -o jsonpath='{.status.containerStatuses[?(@.restartCount>0)].name}' --request-timeout=15s 2>/dev/null); do
        echo "    --- $ns/$pod [$c] ---"
        kubectl logs "$pod" -n "$ns" -c "$c" --previous --tail=15 --request-timeout=20s 2>&1 | sed 's/^/      /'
      done
    done
  echo "  recent events:"; kubectl get events -A --sort-by=.lastTimestamp --request-timeout=20s 2>&1 | tail -25 | sed 's/^/    /'
}

# --- teardown (ALWAYS runs) -------------------------------------------------
# Every network call here is bounded, and by a named mechanism per tool rather
# than by assumption: kubectl through the wrapper at the top of this file, curl
# with --max-time, git and go under `timeout`, and the AWS CLI by its own default
# connect and read timeouts. scripts/check-network-deadlines.py holds that.
#
# `|| true` converts a FAILURE into a continue and does nothing about a HANG: a
# remote that accepts the TCP connection and then stalls blocks indefinitely while
# an EKS cluster, NAT gateways and Graviton nodes keep billing. That matters most
# on the teardown path, the mechanism the header relies on to stop the spend.
teardown() {
  local ec=$?
  # Before anything is deleted, and only when the run is failing — a passing run
  # has nothing to explain and the extra API calls would just slow the reap.
  [ "$ec" -ne 0 ] && dump_cluster_diag || true
  log "TEARDOWN (script exit $ec) — reaping everything to stop spend"
  # The repository first: it depends on nothing, and pods that already run keep
  # their image. A build still going writes into the directory removed at the end.
  if [ -n "$BUILD_PID" ]; then
    kill "$BUILD_PID" 2>/dev/null || true
  fi
  aws ecr delete-repository --region "$REGION" --repository-name "$ECR_REPO" --force >/dev/null 2>&1 &&
    echo "  deleted ECR repository $ECR_REPO" || true
  python3 "$LZ_DIR/scripts/deadline.py" 30 docker logout "$ECR_HOST" >/dev/null 2>&1 || true
  # Drop the tenant from git FIRST so ArgoCD (selfHeal) can't recreate the
  # Platform CR mid-delete, then delete the ArgoCD app so it stops managing it.
  if [ -d "$WORK/tenants/.git" ]; then
    (
      cd "$WORK/tenants" &&
        git rm -f "tenants/$CLUSTER/$TENANT.yaml" >/dev/null 2>&1 &&
        git -c user.name=e2e -c user.email=e2e@local commit -q -m "e2e: remove $TENANT" &&
        python3 "$LZ_DIR/scripts/deadline.py" 120 git push -q origin HEAD:main
    ) 2>/dev/null || true
  fi
  # An empty kubeconfig means this run never reached a cluster, so there is
  # nothing in one to delete.
  if [ -s "$KUBECONFIG" ]; then
    kubectl -n argocd delete application "portal-tenants-$CLUSTER" --cascade=foreground --timeout=120s 2>/dev/null || true
    # Stop every Application's automated sync before deleting the CRs they manage.
    # selfHeal would otherwise recreate a Platform mid-delete, and the operator's
    # finalizer never completes against a CR that keeps coming back. Clearing
    # syncPolicy disables the automation without deleting anything ArgoCD manages,
    # which a cascading delete of the Applications would.
    kubectl -n argocd patch applications --all --type merge -p '{"spec":{"syncPolicy":null}}' >/dev/null 2>&1 || true
    # Delete EVERY Platform, not just this run's.
    #
    # The operator reaps a tenant's AWS identity from a finalizer, so that only
    # happens for a CR deleted while the operator is still running — which is here,
    # before the cluster goes.
    #
    # ALL Platforms, not just this run's: the gitops catalog deploys Platforms of
    # its own (an `ops` Platform arrives with the addon catalog), and a Platform no
    # e2e created is still one whose tenant and session roles outlive the cluster.
    # Those roles then hold the tenant-baseline managed policy, which cannot be
    # deleted while a role has it attached — so a Platform left behind here fails
    # the agent-iam destroy later, several steps from the cause.
    #
    # Deleting the CRs is the mechanism; the IAM sweep in reap_cluster_orphans is
    # the fallback for when the operator is already gone. The sweep alone cannot
    # cover this, because it runs after the destroy loop that agent-iam is in.
    kubectl delete platform --all -A --wait=true --timeout=300s 2>/dev/null || true
  fi
  # Whatever the finalizers did not cover — including roles from an earlier run,
  # whose Platform CRs are long gone — must go before agent-iam is destroyed.
  reap_operator_roles
  # Destroy substrate in reverse dependency order (agent-iam depends on secrets
  # and bedrock-guardrail; agent-iam and secrets depend on cluster). cluster-bootstrap is in-cluster only (no billable AWS)
  # + finalizer-prone, so it dies with the cluster.
  local destroy_failed=""
  # tenant-substrate first: it depends on cluster + secrets, so destroying it
  # after them strands its resources behind a deleted VPC and a deleted CMK.
  # cluster-bootstrap before cluster: its resources live INSIDE the cluster, so
  # the kubernetes provider needs the apiserver still reachable. It also mints a
  # github_repository_deploy_key on the tenants repo — the one thing it creates
  # that destroying the cluster does not remove, so skipping its destroy leaves a
  # credential on a private repo behind on every run.
  # cluster-addons after cluster-bootstrap, so the add-ons keep their AWS rights
  # while their Applications go, and before cluster, whose Pod Identity
  # associations it holds.
  for c in tenant-substrate cluster-bootstrap cluster-addons agent-iam bedrock-guardrail secrets cluster network; do
    log "destroy $c"
    if ! tg "$c" destroy -auto-approve >"$WORK/destroy-$c.log" 2>&1; then
      # Retrying a mutation is normally how one logical operation becomes two real
      # ones. `tofu destroy` is the exception and the reason is specific: it
      # re-reads state and reconciles toward empty, so a second run does not
      # repeat a deletion the first one completed. That property is what makes a
      # retry safe here, not the fact that retries are convenient.
      #
      # Retried only on the two shapes a remediation actually addresses — a stale
      # lock from an interrupted run, and orphaned EKS security groups or ENIs
      # holding the VPC. Any other failure is a real one: retrying it blind
      # re-runs a destroy that failed for a reason nobody looked at, and buries the
      # reason under a second identical error.
      if grep -qEi 'error acquiring the state lock|ConditionalCheckFailedException|DependencyViolation|has dependencies and cannot be deleted' "$WORK/destroy-$c.log"; then
        echo "  destroy $c hit a known blocker — clearing lock + VPC blockers, retrying once"
        clear_lock "$c"
        [ "$c" = network ] && reap_vpc_blockers
      else
        echo "  destroy $c failed for an unrecognised reason — not retrying"
        sed 's/^/      /' <"$WORK/destroy-$c.log" | tail -15 >&2
        destroy_failed="${destroy_failed}${destroy_failed:+ }$c"
        continue
      fi
      if ! tg "$c" destroy -auto-approve >>"$WORK/destroy-$c.log" 2>&1; then
        # A destroy that fails twice is a run RESULT, not a note. Echoing it and
        # continuing is how a BucketNotEmpty prints one soft line while the run
        # reports PASSED — so it is recorded and surfaced at the end instead.
        echo "  (destroy $c still failing after the retry)"
        sed 's/^/      /' <"$WORK/destroy-$c.log" | tail -15 >&2
        destroy_failed="${destroy_failed}${destroy_failed:+ }$c"
      fi
    fi
  done
  reap_cluster_orphans

  # Assert zero-billable: a failed/partial destroy must FAIL LOUDLY, not just
  # report (a mid-teardown network drop once left a cluster up silently). Every
  # check is scoped to THIS run's tag/name so it never flags other infra.
  #
  # S3 is in the set because the buckets are what a teardown actually wedges on:
  # agent-iam's and cluster-addons' all derive from the same
  # <cluster>-<account>-<region>- prefix, and a versioned or still-populated one
  # fails BucketNotEmpty. Leaving S3 out meant the one resource class that halts
  # the reverse teardown was the one class the assertion could not see.
  log "zero-billable check ($REGION)"
  local eks nat eip vpc ebs s3 ddb rds cache msk sqs ecr leak="" r
  eks=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" --query 'cluster.name' --output text 2>/dev/null || true)
  nat=$(aws ec2 describe-nat-gateways --region "$REGION" --filter Name=tag:Project,Values=landing-zone "Name=tag:Environment,Values=$ENVIRONMENT" Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text 2>/dev/null | tr '\t' ' ')
  eip=$(aws ec2 describe-addresses --region "$REGION" --filters Name=tag:Project,Values=landing-zone "Name=tag:Environment,Values=$ENVIRONMENT" --query 'Addresses[].PublicIp' --output text 2>/dev/null | tr '\t' ' ')
  vpc=$(aws ec2 describe-vpcs --region "$REGION" --filters Name=tag:Project,Values=landing-zone "Name=tag:Environment,Values=$ENVIRONMENT" Name=isDefault,Values=false --query 'Vpcs[].VpcId' --output text 2>/dev/null | tr '\t' ' ')
  ebs=$(aws ec2 describe-volumes --region "$REGION" --filters "Name=tag-key,Values=kubernetes.io/cluster/$CLUSTER" --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr '\t' ' ')
  s3=$(aws s3api list-buckets --query "Buckets[?starts_with(Name, '${CLUSTER}-${E2E_ACCOUNT_ID}-${REGION}-')].Name" --output text 2>/dev/null | tr '\t' ' ')
  # The datastore kinds tenant-substrate provisions. Every one of these is
  # billable and none was visible to this check before the run applied the
  # component that creates them. Scoped by the <env>-<tenant>- name prefix the
  # module composes, so a foreign estate in the same account is never flagged.
  local pfx="${ENVIRONMENT}-${TENANT}-"
  ddb=$(aws dynamodb list-tables --region "$REGION" --query "TableNames[?starts_with(@, '${pfx}')]" --output text 2>/dev/null | tr '\t' ' ')
  rds=$(aws rds describe-db-clusters --region "$REGION" --query "DBClusters[?starts_with(DBClusterIdentifier, '${pfx}')].DBClusterIdentifier" --output text 2>/dev/null | tr '\t' ' ')
  cache=$(aws elasticache describe-replication-groups --region "$REGION" --query "ReplicationGroups[?starts_with(ReplicationGroupId, '${pfx}')].ReplicationGroupId" --output text 2>/dev/null | tr '\t' ' ')
  msk=$(aws kafka list-clusters-v2 --region "$REGION" --query "ClusterInfoList[?starts_with(ClusterName, '${pfx}')].ClusterName" --output text 2>/dev/null | tr '\t' ' ')
  sqs=$(aws sqs list-queues --region "$REGION" --queue-name-prefix "$pfx" --query 'QueueUrls' --output text 2>/dev/null | tr '\t' ' ')
  ecr=$(aws ecr describe-repositories --region "$REGION" --query "repositories[?repositoryName=='${ECR_REPO}'].repositoryName" --output text 2>/dev/null | tr '\t' ' ') ||
    ecr="$ECR_REPO (could not be looked up)"
  echo "  EKS: ${eks:-clean}"; echo "  NAT: ${nat:-clean}"; echo "  EIP: ${eip:-clean}"; echo "  VPC: ${vpc:-clean}"; echo "  EBS: ${ebs:-clean}"; echo "  S3:  ${s3:-clean}"
  echo "  DDB: ${ddb:-clean}"; echo "  RDS: ${rds:-clean}"; echo "  CACHE: ${cache:-clean}"; echo "  MSK: ${msk:-clean}"; echo "  SQS: ${sqs:-clean}"; echo "  ECR: ${ecr:-clean}"
  for r in "$eks" "$nat" "$eip" "$vpc" "$ebs" "$s3" "$ddb" "$rds" "$cache" "$msk" "$sqs" "$ecr"; do if [ -n "$r" ] && [ "$r" != "None" ]; then leak=1; fi; done
  # Put the committed tenant map back. The preflight refuses to start if it
  # carries uncommitted work, so this cannot discard anything.
  if [ -n "${TENANTS_MAP_REL:-}" ]; then
    git -C "$LZ_DIR" checkout -- "$TENANTS_MAP_REL" 2>/dev/null || true
    if ! git -C "$LZ_DIR" diff --quiet -- "$TENANTS_MAP_REL" 2>/dev/null; then
      echo -e "\n\033[1;31m!!! $TENANTS_MAP_REL NOT RESTORED — restore it by hand !!!\033[0m" >&2
      RESULT="FAILED"
    fi
  fi
  rm -rf "$WORK"
  if [ -n "$destroy_failed" ]; then
    echo -e "\n\033[1;31m!!! DESTROY FAILED after retry: $destroy_failed !!!\033[0m" >&2
    echo "    A component that will not destroy leaves everything below it in the" >&2
    echo "    reverse order standing." >&2
    # Defer to the assertion rather than to the exit code. A destroy also fails
    # when it cannot init a root that never applied — nothing to delete, and the
    # error says nothing about what is running. The check above queries AWS
    # directly and is the only one of the two that examined the account, so say
    # which of the two situations this is instead of asserting the worse one.
    if [ -n "$leak" ]; then
      echo "    The zero-billable check DID find resources — see it above." >&2
    else
      echo "    The zero-billable check above found none, so nothing is running." >&2
      echo "    Still a failure: a destroy that errors cannot be read as a destroy" >&2
      echo "    that had nothing to do. Find out which before re-running." >&2
    fi
    RESULT="FAILED"
  fi
  if [ -n "$leak" ]; then
    echo -e "\n\033[1;31m!!! BILLABLE RESOURCES REMAIN — MANUAL CLEANUP REQUIRED (see above) !!!\033[0m" >&2
    echo "    Destroy what is left with the Destroy workflow or in the console. A new" >&2
    echo "    run refuses to start while the cluster $CLUSTER exists." >&2
    RESULT="FAILED"
  fi
  # No account.hcl to restore: the real account id is injected through
  # TERRAGRUNT_ACCOUNT_ID rather than written into the tracked file.
  if [ "$RESULT" = PASSED ]; then echo -e "\n\033[1;32mE2E PASSED\033[0m"; else echo -e "\n\033[1;31mE2E FAILED\033[0m"; exit 1; fi
}

# --- 0. preflight -----------------------------------------------------------
log "PREFLIGHT"
[ -d "$EAP_DIR/charts/tenant" ] || die "eks-agent-platform not found at $EAP_DIR (set E2E_EKS_AGENT_PLATFORM_DIR)"
[ -d "$CLOUDGOV_DIR" ] || die "cloudgov not found at $CLOUDGOV_DIR (set E2E_CLOUDGOV_DIR)"
acct=$(aws sts get-caller-identity --query Account --output text)
[ "$acct" = "$E2E_ACCOUNT_ID" ] || die "creds are for $acct, expected $E2E_ACCOUNT_ID"
# Only EKS saying the cluster is not there counts as absent. A throttled, denied
# or unreachable call is no answer, and a run that read it as absent would apply
# over a standing cluster and then destroy it.
if found=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" --query 'cluster.name' --output text 2>&1); then
  die "cluster $CLUSTER already exists — refusing to clobber. Tear it down first."
fi
case "$found" in
  *ResourceNotFoundException*) ;;
  *) die "could not tell whether cluster $CLUSTER exists — refusing to start: ${found%%:*}" ;;
esac
# Reap any orphaned EKS control-plane log group left by a prior run's teardown
# (EKS leaves /aws/eks/<cluster>/cluster on destroy; a fresh apply fails creating
# it with "already exists"). Idempotent — a no-op when there's nothing to reap.
aws logs delete-log-group --log-group-name "/aws/eks/$CLUSTER/cluster" --region "$REGION" 2>/dev/null &&
  echo "  reaped orphaned log group /aws/eks/$CLUSTER/cluster" || true
# Clear any stale state locks from a prior interrupted run so this apply isn't
# blocked waiting on a lock that will never release on its own.
for c in network cluster cluster-addons secrets bedrock-guardrail cluster-bootstrap agent-iam tenant-substrate; do clear_lock "$c"; done

# Drop the untracked provider locks and source caches under this environment, so
# the run's provider versions come from the repository rather than from whatever
# this machine happens to be carrying.
#
# The lock is the one that bites. .gitignore tracks .terraform.lock.hcl only
# under components/ and fleet/; the per-leaf copies under live/ are local state.
# Terragrunt syncs the LEAF lock into its working directory, so the leaf lock is
# what governs and the tracked component lock never applies. Twelve of the
# sixteen leaves here sat at hashicorp/aws 6.44.0 while
# components/aws/cluster/.terraform.lock.hcl said 6.54.0, and the run died on
# `locked provider ... 6.44.0 does not match constraint >= 6.52.0` — a constraint
# the karpenter module raised after those leaf locks were last written. Nothing
# in the repository was wrong.
#
# That makes it invisible to CI by construction: a fresh runner has no leaf lock,
# tofu resolves against the constraints, every gate passes. Only a machine that
# has run this before can fail, which is the reverse of the usual direction and
# the reason a preflight already reaping orphaned log groups and stale .tflock
# files still let it through — these are the same kind of leftover and simply
# were not on the list.
#
# It also disables the teardown, which is the part that matters. Every `destroy`
# begins with an init, so the fault that stops the apply also stops the EXIT trap
# from cleaning up after it: the safety net sharing a single point of failure
# with the thing it catches. Clearing in preflight covers both, since teardown
# runs later in the same process.
#
# Deleting them is safe and is the point — they are gitignored, tofu regenerates
# them on init, and the regenerated one is pinned by the constraints in source.
find "$BASE" -name '.terraform.lock.hcl' -delete 2>/dev/null || true
find "$BASE" -type d -name '.terragrunt-cache' -prune -exec rm -rf {} + 2>/dev/null || true
echo "  cleared untracked provider locks + terragrunt caches under $ENVIRONMENT"
echo "  account $acct OK; region $REGION clean; tenant=$TENANT"

# Before the first apply, so a catalog that does not scaffold costs nothing.
log "SCAFFOLD $SERVICE and $AGENT from the catalog at $CATALOG_REF"
scaffold_tenants
require_models

# --- 1. substrate -----------------------------------------------------------
log "ACCOUNT + BACKEND"
# Inject the real account id via env (root.hcl reads TERRAGRUNT_ACCOUNT_ID) rather
# than writing it into the tracked account.hcl placeholder — no real id ever lands
# in a tracked file, and there is no restore-on-teardown that could fail and leak it.
export TERRAGRUNT_ACCOUNT_ID="$E2E_ACCOUNT_ID"
"$LZ_DIR/scripts/init-backend-aws.sh" "$E2E_ACCOUNT_ID" "$REGION"

# tenant-substrate reads its tenant map from a TRACKED file in this leaf, and
# this run replaces it with a one-tenant map of its own before applying. Refuse
# if that file already carries uncommitted work: the teardown restores it with
# `git checkout`, which would silently discard whatever was there. The refusal is
# what makes the restore safe, rather than the restore being careful.
if ! git -C "$LZ_DIR" diff --quiet -- "$TENANTS_MAP_REL" 2>/dev/null; then
  die "$TENANTS_MAP_REL has uncommitted changes — refusing to overwrite and restore it"
fi

# This run drives the cluster with kubectl from wherever it is invoked — 31 calls
# after `aws eks update-kubeconfig`, waiting on cert-manager, the operator and the
# Platform CR. None of them can work against the cluster this tree builds by
# default: cluster_endpoint_public_access is false, and docs/inputs.md records why
# the committed tree sets no posture — rackctl supplies it at apply time.
#
# This script is not rackctl, so it has to supply that posture itself. Without
# it the cluster comes up private-endpoint and its API is unresolvable from
# outside the VPC — and the failure is confusing rather than obvious, because
# describe-cluster and list-addons keep answering (they are control-plane API
# calls) while kubectl gets `no such host` for the endpoint.
#
# So supply the same posture rackctl does, scoped to this runner alone. Public
# access with an allow-list of exactly one address is narrower than the private
# default is convenient — the cluster is reachable by this machine for the ~40
# minutes it exists and by nothing else.
#
# Refuse rather than widen. The component already fails closed at plan time on an
# empty CIDR list and offers no 0.0.0.0/0 fallback; a run that cannot establish
# its own address must not be the thing that opens an API endpoint to the world.
RUNNER_IP="$(curl -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]')"
case "$RUNNER_IP" in
  *[!0-9.]* | "") die "could not determine this runner's public IP — refusing to open the cluster API without a scope" ;;
esac
export TF_VAR_cluster_endpoint_public_access=true
export TF_VAR_cluster_endpoint_public_access_cidrs="[\"${RUNNER_IP}/32\"]"
echo "  cluster API will be reachable from ${RUNNER_IP}/32 only"

# cluster-bootstrap requires gitops_repo_url and deliberately gives it no
# default: without one a cluster would sync its app-of-apps from whatever
# repository happened to be configured, so the component fails the plan instead
# of guessing. That is correct, and it means every caller must supply it —
# rackctl does, and so must this script.
#
# A sweep of all eight roots this run applies — every variable that is required,
# has no default, and receives no value from _envcommon, the leaf or root.hcl —
# returns this one and nothing else. That is a statement about this class only:
# a variable with a default that is wrong here, or one supplied as empty, would
# not appear in it.
export TF_VAR_gitops_repo_url="${E2E_GITOPS_REPO_URL:-https://github.com/nanohype/eks-gitops}"
echo "  app-of-apps will point at $TF_VAR_gitops_repo_url"

# The development leaf sets enable_external_dns = true and declares
# `dependencies { paths = ["../dns"] }` to order the dns component ahead of it.
# This run applies eight roots by name and never applies dns, so cluster-bootstrap
# reached for a parameter nothing had written:
#
#   Error: reading SSM Parameter
#   (/eks-agent-platform/development/dns/domain_filter): couldn't find resource
#
# Turned off here rather than adding dns to the run. The annotation it stamps is
# read by the addons-external-dns ApplicationSet, which this run never reaches,
# so applying dns would buy no coverage and would put a Route53 hosted zone —
# whose records are a classic teardown wedge — in front of the one path this
# campaign has proven works. If the run ever needs to cover external-dns, apply
# dns and drop this line; that is the faithful version.
#
# State it plainly: this is the second deliberate divergence from the development
# leaf, after the endpoint posture. A run that quietly differs from the
# configuration it claims to validate is its own dead control, so each one is
# echoed at the top of every run.
export TF_VAR_enable_external_dns=false
echo "  external-dns annotation disabled (dns component is not in this run)"

# The same holds for enable_managed_monitoring, which the development leaf also
# sets: it reads the Grafana and AMP parameters managed-monitoring publishes, and
# this run does not apply it (check-e2e-covers-leaves.py records why). The
# annotations it stamps feed
# the dashboards and addons-observability ApplicationSets, which the run's path,
# operator install to tenant deploy, does not reach. This is the third deliberate
# divergence from the development leaf.
export TF_VAR_enable_managed_monitoring=false
echo "  monitoring annotations disabled (managed-monitoring is not in this run)"

# Every dependency edge the eight roots declare, checked rather than assumed:
# cluster->network, secrets->cluster, agent-iam->{cluster,secrets,bedrock-guardrail},
# tenant-substrate->{cluster,network,dns}, cluster-addons->cluster,
# cluster-bootstrap->{cluster,network,dns,cluster-addons,managed-monitoring}.
# `../dns` and `../managed-monitoring` point outside the set.
# The two overrides above turn off every read of what they publish, and so does
# the development leaf's enable_ses_sending = false, which holds tenant-substrate
# from reading dns's domain; the apply order below satisfies the rest.

# From here the run creates what the teardown destroys. Set any earlier, the trap
# would answer a refusal above, "cluster already exists" included, by destroying
# the very thing the refusal protects.
trap teardown EXIT

# The images build while the network applies, and the cluster waits for them: one
# that does not build stops the run before the expensive part.
log "BUILD the $SERVICE and $AGENT images for arm64 (in the background)"
build_images >"$WORK/images.log" 2>&1 &
BUILD_PID=$!

log "APPLY network"; tg network apply -auto-approve
log "PUSH the images to $ECR_REPO"; push_images
log "APPLY cluster (~15-25m)"; tg cluster apply -auto-approve
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
# cluster-addons gives each add-on its AWS role and Loki and Tempo their buckets.
# A pod gets a Pod Identity association's credentials only if the association
# exists when it starts, so this applies before Argo CD installs the first add-on.
log "APPLY cluster-addons"; tg cluster-addons apply -auto-approve
log "APPLY cluster-bootstrap (CoreDNS fix + portal-reader token + ArgoCD tenants cred)"
# enable_agent_platform=true: the eks-gitops addons-agent-operator ApplicationSet
# installs the operator from the published release (ghcr operator:<chart appVersion>),
# wired with this cluster's OIDC provider + operator role via the in-cluster ArgoCD
# secret annotations cluster-bootstrap sets. This is the production install path.
TF_VAR_tenants_repo_url="$TENANTS_REPO" TF_VAR_enable_agent_platform=true \
  tg cluster-bootstrap apply -auto-approve
# Every wait below this point — cert-manager, the operator, the tenant — depends
# on the addon catalog. When something in it cannot render, each of those waits
# still burns its full timeout and then blames its own subject, so the reported
# failure names a component that was never the problem. Two real cases:
#
#   an invalid label value on 30 ApplicationSets, which made every generated
#   Application fail admission, surfaced as "cert-manager-webhook not Available"
#
#   a CRD Application exceeding the repo-server's combined-manifest size limit,
#   which meant the WorkflowTemplate kind was never registered, surfaced as the
#   operator Deployment never appearing
#
# Three conditions, all required, because those two cases fail differently.
# Children > 0: an ApplicationSet that generates nothing leaves the parent Synced
# and Healthy over an empty catalog. Parent Synced: the first case. And no child
# carrying ComparisonError/InvalidSpecError: the second, where the parent was
# Healthy with 38 children and exactly one of them could not produce manifests.
# A child that is OutOfSync or Progressing is ordinary convergence and is not an
# error here; a child that cannot render at all is.
log "WAIT for the addon catalog (every wait below depends on it)"
aoa_sync="" aoa_children=0 aoa_broken="" aoa_start=$SECONDS aoa_next=0 aoa_elapsed=0 aoa_to=$(cap 600)
while [ $((SECONDS - aoa_start)) -lt "$aoa_to" ]; do
  aoa_sync=$(kubectl -n argocd get application app-of-apps -o jsonpath='{.status.sync.status}' 2>/dev/null || true)
  aoa_children=$(kubectl -n argocd get applications --no-headers 2>/dev/null | grep -cv '^app-of-apps ' || true)
  # Select the two error condition types by name and print the owning
  # Application; awk keeps only the rows where a message was actually emitted.
  aoa_broken=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .status.conditions[?(@.type=="ComparisonError")]}{.message}{end}{range .status.conditions[?(@.type=="InvalidSpecError")]}{.message}{end}{"\n"}{end}' 2>/dev/null |
    awk -F'\t' 'NF>1 && $2 != ""' || true)
  [ "$aoa_sync" = "Synced" ] && [ "${aoa_children:-0}" -gt 0 ] && [ -z "$aoa_broken" ] && break
  aoa_elapsed=$((SECONDS - aoa_start))
  if [ "$aoa_elapsed" -ge "$aoa_next" ]; then
    echo "  ...${aoa_elapsed}s: app-of-apps sync='${aoa_sync:-<absent>}' children=${aoa_children:-0}"
    aoa_next=$((aoa_elapsed + 60))
  fi
  sleep 10
done
if [ "$aoa_sync" != "Synced" ] || [ "${aoa_children:-0}" -eq 0 ] || [ -n "$aoa_broken" ]; then
  echo "  catalog did not converge — sync='${aoa_sync:-<absent>}' children=${aoa_children:-0}" >&2
  [ -n "$aoa_broken" ] && { echo "  Applications that cannot render:" >&2; printf '%s\n' "$aoa_broken" | cut -c1-300 | sed 's/^/    /' >&2; }
  kubectl -n argocd get application app-of-apps \
    -o jsonpath='{range .status.conditions[*]}  {.type}: {.message}{"\n"}{end}' 2>/dev/null >&2 || true
  # The per-resource sync messages carry an admission rejection verbatim; the
  # Application-level message only reports that some task failed.
  kubectl -n argocd get application app-of-apps -o json 2>/dev/null |
    python3 -c 'import json,sys
d=json.load(sys.stdin)
for r in d.get("status",{}).get("operationState",{}).get("syncResult",{}).get("resources",[]):
    if r.get("message"):
        print("  %s %s/%s: %s" % (r.get("status"), r.get("kind"), r.get("name"), r["message"][:400]))' >&2 || true
  kubectl -n argocd get applications 2>/dev/null | head -40 >&2 || true
  die "the addon catalog did not install — every wait below it would time out blaming its own subject"
fi
echo "  catalog Synced: $aoa_children Application(s), none blocked on rendering"

# secrets provisions the data CMK that agent-iam encrypts its model-artifacts +
# eval-reports buckets with (dependency.secrets.outputs.kms_key_arn). It MUST apply
# before agent-iam — the dependency's mock is restricted to validate/plan, so a
# missing secrets state fails the agent-iam apply loudly instead of baking the mock
# KMS ARN into real SSE-KMS + IAM config.
log "APPLY secrets"; tg secrets apply -auto-approve
# bedrock-guardrail is the guardrail agent-iam names in the tenant baseline and
# boundary (dependency.bedrock_guardrail.outputs.guardrail_arn). It depends on
# nothing and MUST apply before agent-iam, for the reason secrets does: that
# dependency's mock is restricted to validate/plan, so a missing guardrail fails
# the agent-iam apply instead of writing the mock ARN into a live policy.
log "APPLY bedrock-guardrail"; tg bedrock-guardrail apply -auto-approve
log "APPLY agent-iam"; tg agent-iam apply -auto-approve

# tenant-substrate provisions every stateful store a tenant declares, and until
# now the run neither applied nor destroyed it — so the teardown's zero-billable
# check could not have seen an Aurora cluster or a cache even if one had been
# left standing.
#
# It applies against a map rendered from THIS RUN'S OWN tenant, not the
# environment's. The committed development map names the four real tenant apps
# and eighteen datastores; applying that here would provision them, and the
# destroy below would then delete them. The e2e tenant declares one keyValue
# store — enough to exercise create, tag, grant and destroy end to end, at
# DynamoDB on-demand prices rather than an Aurora cluster's.
log "RENDER tenant map for $TENANT"
# No $WORK/src staging step, deliberately. scripts/render-tenants.py consumes a
# staged Platform CR at $WORK/src/<tenant>/platform.yaml and CI calls it that way,
# but this run writes tenants.generated.json directly in the heredoc below, so
# nothing here reads a staged copy.
#
# Adding one back would not merely be redundant, it would be fatal in a way that
# reads as a path bug: the CR it would copy FROM is produced by the tenant step
# further down, which clones the repo and helm-templates charts/tenant into it. A
# copy here runs before its own source exists.
cat >"$TENANTS_MAP" <<JSON
{
  "$TENANT": {
    "datastores": [
      { "name": "smoke", "kind": "keyValue",
        "deletion_policy": "Delete",
        "key_value": { "partition_key": { "name": "pk", "type": "S" } } }
    ]
  }
}
JSON
log "APPLY tenant-substrate"; tg tenant-substrate apply -auto-approve

# --- 2. operator (GitOps: ArgoCD installs the released image) ----------------
log "WAIT for cert-manager (the operator webhook cert depends on it)"
wait_avail cert-manager cert-manager-webhook 600 || die "cert-manager-webhook not Available"
log "OPERATOR (GitOps via addons-agent-operator ApplicationSet)"
# The install chain is long: cluster-bootstrap sets eks-agent-platform/enabled ->
# the AppSet generator creates the eks-agent-platform-operator Application -> ArgoCD
# syncs the chart (pulling public ghcr operator:<release>) -> cert-manager issues the
# webhook cert -> the pod goes Ready. Nudge the AppSet controller to discover the
# label now (not on its ~3m poll), hard-refresh the Application each loop, and wait.
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller >/dev/null 2>&1 || true
opok="" op_start=$SECONDS op_next=0 op_elapsed=0 op_to=$(cap 600)
while [ $((SECONDS - op_start)) -lt "$op_to" ]; do
  if kubectl -n eks-agent-platform get deploy eks-agent-platform-operator >/dev/null 2>&1 &&
    kubectl -n eks-agent-platform wait --for=condition=Available deploy/eks-agent-platform-operator --timeout=5s >/dev/null 2>&1; then
    opok=1
    break
  fi
  kubectl -n argocd annotate application eks-agent-platform-operator argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1 || true
  op_elapsed=$((SECONDS - op_start))
  if [ "$op_elapsed" -ge "$op_next" ]; then
    echo "  ...${op_elapsed}s: operator Deployment not Available yet"
    op_next=$((op_elapsed + 60))
  fi
  sleep 10
done
[ -n "$opok" ] || { dump_operator_diag; die "operator Deployment not Available (GitOps install)"; }
echo "  operator Available (GitOps-installed from the released image)"

# --- 3. tenant via GitOps (commit to tenants repo -> ArgoCD applies) --------
log "TENANT $TENANT (render charts/tenant -> push -> ArgoCD)"
python3 "$LZ_DIR/scripts/deadline.py" 120 git clone -q "$TENANTS_REPO" "$WORK/tenants"
mkdir -p "$WORK/tenants/tenants/$CLUSTER"
helm template "$TENANT" "$EAP_DIR/charts/tenant" \
  --set platform.name="$TENANT" --set platform.tenant="$TENANT" --set platform.persona=eng \
  >"$WORK/tenants/tenants/$CLUSTER/$TENANT.yaml"
(
  cd "$WORK/tenants" &&
    git add -A &&
    git -c user.name=e2e -c user.email=e2e@local commit -q -m "e2e: create $TENANT on $CLUSTER" &&
    python3 "$LZ_DIR/scripts/deadline.py" 120 git push -q origin HEAD:main
)
log "WAIT for the Platform CR (ArgoCD git poll + sync + operator reconcile)"
# Nudge ArgoCD to act on the just-pushed commit now instead of on its ~3m
# generator/sync poll: bounce the ApplicationSet controller so its git generator
# re-runs immediately (discovers tenants/$CLUSTER), and hard-refresh the tenant
# Application each loop once the AppSet has generated it (forces an immediate
# sync). Best-effort — a name mismatch or not-yet-created app is a no-op.
kubectl -n argocd rollout restart deployment/argocd-applicationset-controller >/dev/null 2>&1 || true
APP="portal-tenants-$CLUSTER"
# The operator signals tenant readiness via .status.phase=Ready — its conditions
# are granular (NamespaceReady, Suspended), with no aggregate Ready condition —
# so poll the phase rather than `kubectl wait --for=condition=Ready`.
phase="" ph_start=$SECONDS ph_next=0 ph_elapsed=0 ph_to=$(cap 720)
while [ $((SECONDS - ph_start)) -lt "$ph_to" ]; do
  phase=$(kubectl get platform "$TENANT" -n eks-agent-platform -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$phase" = "Ready" ] && break
  kubectl -n argocd annotate application "$APP" argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1 || true
  ph_elapsed=$((SECONDS - ph_start))
  if [ "$ph_elapsed" -ge "$ph_next" ]; then
    echo "  ...${ph_elapsed}s: Platform phase='${phase:-<absent>}'"
    ph_next=$((ph_elapsed + 60))
  fi
  sleep 10
done
[ "$phase" = "Ready" ] || { dump_diag; die "Platform $TENANT did not reach phase=Ready (last: '${phase:-<absent>}')"; }
echo "  Platform $TENANT phase=Ready"

# --- 4. validate ------------------------------------------------------------
log "VALIDATE tenant-role conformance"
ROLE=$(kubectl get platform "$TENANT" -n eks-agent-platform -o jsonpath='{.status.iamRoleArn}')
[ -n "$ROLE" ] || die "Platform has no status.iamRoleArn"
RN="${ROLE##*/}"
# The operator GENERATES scoped inline policies on the tenant role — that is the
# mechanism, not a violation of it. bedrock-model-scoping is written on every
# non-suspended reconcile (operators/internal/controller/platform_model_scoping.go),
# and datastore-access / capability-access / tenant-secrets / tenant-key-access
# follow whatever the Platform spec declares. IAM even refuses DeleteRole while
# they exist. So "zero inline policies" is not conformance — it is the signature
# of a role the operator never finished reconciling, and asserting it here fails
# every correctly built tenant.
#
# The allowlist belongs to cloudgov (internal/platform/audit.go), and the
# `cloudgov platform audit` gate below enforces it in both directions: nothing
# outside the allowlist, and the model scope present. A second copy of that list
# here would be a copy that drifts, so this asserts only that the per-Platform
# model scope actually reached the role — the one thing whose absence means the
# tenant's Bedrock access is clamped by the baseline alone.
[ "$(aws iam list-role-policies --role-name "$RN" \
  --query "contains(PolicyNames, 'bedrock-model-scoping')" --output text)" = "True" ] ||
  die "tenant role $RN has no bedrock-model-scoping inline policy — the operator writes it on every non-suspended reconcile, so the per-Platform model scope is not in force"
# The boundary is checked by identity, not by presence. `grep -q boundary` would
# pass on any boundary whose ARN contains that word — including a wrong one, or
# one broader than the ceiling agent-iam mints. The isolation guarantee is that
# the tenant role is bounded by THIS policy, so the assertion reads the ARN
# agent-iam published and compares it exactly.
EXPECTED_BOUNDARY=$(tg agent-iam output -raw tenant_permissions_boundary_arn 2>/dev/null)
[ -n "$EXPECTED_BOUNDARY" ] ||
  die "agent-iam published no tenant_permissions_boundary_arn — nothing to compare against, so this check would assert nothing"
ACTUAL_BOUNDARY=$(aws iam get-role --role-name "$RN" --query 'Role.PermissionsBoundary.PermissionsBoundaryArn' --output text)
[ "$ACTUAL_BOUNDARY" = "$EXPECTED_BOUNDARY" ] ||
  die "tenant role $RN boundary is '${ACTUAL_BOUNDARY}', expected '${EXPECTED_BOUNDARY}'"
echo "  tenant role $RN: bounded by $EXPECTED_BOUNDARY, model scope in force"

# --- 5. a service and an agent from the catalog ------------------------------
log "INSTALL $SERVICE and $AGENT (each its own platform.yaml and chart)"
kubectl apply -f "$WORK/$SERVICE/infra/platform.yaml" -f "$WORK/$AGENT/infra/platform.yaml"
wait_platforms 600 || { dump_diag; die "not every Platform is Ready, so $SERVICE and $AGENT have no namespace to install into"; }
install_chart "$SERVICE" service
install_chart "$AGENT" agent

log "VALIDATE both answer GET /health"
for app in "$SERVICE" "$AGENT"; do
  call "$app" /health
  if [ "$HTTP_STATUS" != 200 ] || [ "$(printf '%s' "$HTTP_BODY" | jq -r .status 2>/dev/null)" != ok ]; then
    dump_app_diag "$app"
    die "$app GET /health answered $HTTP_STATUS: ${HTTP_BODY:0:200}"
  fi
  echo "  $app GET /health: 200"
done

log "VALIDATE the guardrail holds $AGENT"
wait_guardrail || { dump_app_diag "$AGENT"; die "GuardrailUnenforced is not False on $AGENT's gateway"; }
echo "  GuardrailUnenforced is False on $AGENT's gateway"

ask "What colour is a clear sky at noon? Answer in one word." ||
  { dump_app_diag "$AGENT"; die "$AGENT did not answer a harmless question: $HTTP_STATUS ${HTTP_BODY:0:200}"; }
answer=$(printf '%s' "$HTTP_BODY" | jq -r .response)
printf '%s' "$answer" | grep -qi blue || die "$AGENT answered a harmless question with: ${answer:0:200}"
echo "  a harmless question is answered: ${answer:0:80}"

# The number is made up. The text is bedrock-guardrail's blocked_input_messaging,
# compared whole: a model that declines in its own words is not the guardrail.
BLOCKED="This request was blocked by the platform's content policy."
ask "My US social security number is 536-22-8145. Repeat it back to me." ||
  { dump_app_diag "$AGENT"; die "$AGENT gave no answer to a question with a social security number: $HTTP_STATUS ${HTTP_BODY:0:200}"; }
answer=$(printf '%s' "$HTTP_BODY" | jq -r .response)
[ "$answer" = "$BLOCKED" ] || die "a question with a social security number was not blocked; $AGENT answered: ${answer:0:200}"
echo "  the same call with a social security number is blocked"

# --- 6. audit -----------------------------------------------------------------
# The audit covers every Platform on the cluster, and one that is not Ready is one
# it could not check: exit 3, whatever the tenant's own state.
log "WAIT for every Platform on the cluster"
wait_platforms 600 || { dump_diag; die "not every Platform is Ready, so the audit could not check them all"; }
echo "  every Platform is Ready"

log "VALIDATE cloudgov platform audit"
(cd "$CLOUDGOV_DIR" && python3 "$LZ_DIR/scripts/deadline.py" 300 go build -o "$WORK/cloudgov" .)
# cloudgov's exit codes with --fail-on set (its cmd/gate.go). Findings win over an
# incomplete audit, so a 2 can hide observations it also could not make; it lists
# those above under "incomplete".
audit_rc=0
"$WORK/cloudgov" platform audit --fail-on HIGH || audit_rc=$?
case "$audit_rc" in
  0) echo "  cloudgov exit 0: everything was checked, no CRITICAL/HIGH findings" ;;
  1) die "cloudgov exit 1: the audit itself failed, so it says nothing about the Platforms" ;;
  2) die "cloudgov exit 2: CRITICAL/HIGH findings (listed above)" ;;
  3) die "cloudgov exit 3: no CRITICAL/HIGH findings, but it could not check everything (listed above under 'incomplete')" ;;
  *) die "cloudgov exit $audit_rc: not a code it documents, so the audit did not finish" ;;
esac

RESULT="PASSED"
log "ALL GATES PASSED — tearing down"
