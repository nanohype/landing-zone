# Unit tests for cluster-bootstrap's ArgoCD cluster-registration Secret — the
# object whose labels and annotations drive every eks-gitops ApplicationSet
# generator. This suite pins the managed-monitoring gating: opencost is split into
# its own ApplicationSet that selects on a dedicated `monitoring/managed` label
# (not the generic eks-agent-platform/enabled), because opencost queries Amazon
# Managed Prometheus and can only render on a cluster that also carries the
# monitoring/amp-workspace-id annotation. The label and that annotation share one
# gate — var.enable_managed_monitoring — so a cluster the opencost generator
# selects always has the annotation opencost reads. Drop the label and opencost
# never targets a managed-monitoring cluster; stamp it without the gate and
# opencost targets clusters whose annotation is absent and generates an
# Application that can never render. Both are silent regressions this suite bites.
#
# Runs at command = plan against mocked aws/kubernetes/helm/kubectl/github/tls
# providers. The Secret's metadata is a plain merge()/jsonencode of variables and
# mocked SSM reads, so the labels and annotations render for real at plan time.
#
# github and tls are mocked even though the default tenants_repo_url = "" leaves
# the deploy-key resources at count 0: a resource at count 0 still puts its
# provider in the graph, so a real github provider is configured on every run.
# Configured with an empty owner and a token (GITHUB_TOKEN, or a GitHub CLI
# login the provider falls back to), it looks up the token's user and that
# user's organisation on api.github.com, so an unmocked suite makes live GitHub
# calls, and passes or fails on the caller's token, wherever one is set. The
# tenants-repo runs at the end set the URL and assert what the deploy key and
# ArgoCD's repository Secret are given.
#
# random is not mocked: the AI gateway seeds' ephemeral random_password draws
# locally and calls nothing, and the runs at the end assert where its value
# goes and where it does not.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/test"
      user_id    = "AIDTEST"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition          = "aws"
      dns_suffix         = "amazonaws.com"
      reverse_dns_prefix = "com.amazonaws"
    }
  }
  mock_data "aws_eks_cluster_auth" {
    defaults = {
      token = "mock-eks-token"
    }
  }
  mock_data "aws_ssm_parameter" {
    defaults = {
      value = "mock-ssm-value"
    }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "github" {}
mock_provider "tls" {}

variables {
  environment                        = "staging"
  region                             = "us-east-1"
  cluster_name                       = "staging-platform"
  cluster_endpoint                   = "https://example.eks.us-east-1.amazonaws.com"
  cluster_certificate_authority_data = "dGVzdA==" # base64("test") — decodes cleanly for the provider config
  vpc_id                             = "vpc-0123456789abcdef0"
  gitops_repo_url                    = "https://github.com/nanohype/eks-gitops.git"
  enable_portal_reader               = false
}

# ── managed monitoring ON: the opencost gating label is present and equals the ──
# exact value the eks-gitops addons-opencost selector matches ("true"), and the
# monitoring/amp-workspace-id annotation opencost reads shares the same gate.
run "managed_monitoring_stamps_opencost_label" {
  command = plan

  variables {
    enable_managed_monitoring = true
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["monitoring/managed"] == "true"
    error_message = "with managed monitoring enabled the cluster Secret must carry monitoring/managed=true (the label the eks-gitops addons-opencost generator selects on)"
  }

  # The coupling opencost depends on: the same gate that stamps the label also
  # stamps the AMP workspace-id annotation opencost templates its workspaceId from.
  assert {
    condition     = contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "monitoring/amp-workspace-id")
    error_message = "monitoring/managed and monitoring/amp-workspace-id must be stamped by the same gate, so an opencost-selected cluster always carries the annotation opencost reads"
  }
}

# ── managed monitoring OFF: the label is absent, so the opencost generator does ──
# not target this cluster (and the amp-workspace-id annotation it would read is
# absent too).
run "no_managed_monitoring_omits_opencost_label" {
  command = plan

  variables {
    enable_managed_monitoring = false
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].labels), "monitoring/managed")
    error_message = "without managed monitoring the cluster Secret must not carry monitoring/managed, or opencost would target a cluster that lacks the AMP annotation and can never render"
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "monitoring/amp-workspace-id")
    error_message = "without managed monitoring the amp-workspace-id annotation must also be absent"
  }
}

# ── argo-workflows ON: the artifact-bucket annotation is stamped from the SSM ──
# parameter cluster-addons publishes, so the argo-workflows ApplicationSet can wire
# the real per-cluster S3 artifact repository. Gated on enable_argo_workflows — the
# same seam velero/backup-bucket and external-dns/domain-filter use.
run "argo_workflows_stamps_artifact_bucket_annotation" {
  command = plan

  variables {
    enable_argo_workflows = true
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].annotations["argo-workflows/artifact-bucket"] == "mock-ssm-value"
    error_message = "with Argo Workflows enabled the cluster Secret must carry the argo-workflows/artifact-bucket annotation (read from the cluster-addons SSM parameter) — the S3 artifact repository the argo-workflows ApplicationSet injects"
  }
}

# ── argo-workflows OFF (default): no artifact-bucket annotation, so the SSM read ──
# never runs on a cluster that publishes no bucket, and the argo-workflows
# generator does not target it.
run "no_argo_workflows_omits_artifact_bucket_annotation" {
  command = plan

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "argo-workflows/artifact-bucket")
    error_message = "without Argo Workflows the cluster Secret must not carry argo-workflows/artifact-bucket — the annotation is opt-in and its SSM parameter would not exist"
  }
}

# ── managed-monitoring ON: the Loki + Tempo S3 bucket annotations are stamped by ──
# the same gate, so the addons-observability appset can back logs and traces with
# durable object storage instead of PVCs that die with the cluster.
run "managed_monitoring_stamps_loki_tempo_bucket_annotations" {
  command = plan

  variables {
    enable_managed_monitoring = true
  }

  assert {
    condition = (
      kubernetes_secret_v1.argocd_cluster.metadata[0].annotations["observability/loki-bucket"] == "mock-ssm-value"
      && kubernetes_secret_v1.argocd_cluster.metadata[0].annotations["observability/tempo-bucket"] == "mock-ssm-value"
    )
    error_message = "with managed monitoring enabled the cluster Secret must carry observability/loki-bucket and observability/tempo-bucket (read from the cluster-addons SSM parameters) — the S3 backends the addons-observability ApplicationSet injects"
  }
}

# ── managed-monitoring OFF (default): no Loki/Tempo bucket annotations, so the SSM ──
# reads never run and the appset falls back to filesystem storage.
run "no_managed_monitoring_omits_loki_tempo_annotations" {
  command = plan

  assert {
    condition = (
      !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "observability/loki-bucket")
      && !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "observability/tempo-bucket")
    )
    error_message = "without managed monitoring the cluster Secret must not carry the observability/*-bucket annotations — they are opt-in and their SSM parameters would not be read"
  }
}

# ── network mode create: the cluster Secret carries the network_mode label so ──
# eks-gitops generators can select on it unconditionally, publishes no subnet
# annotations (a create cluster's load balancers auto-discover subnets by the ELB
# role tags it stamps), and the network-config ConfigMap the eks-gitops Kyverno
# subnet-injection policy reads exists with empty CSVs. Subnet IDs are set here
# even though the mode is create — the live envcommon passes network's outputs
# through unconditionally, so this proves the component's own mode gate is
# load-bearing: create-mode subnets are dropped, not just absent by default.
run "create_mode_publishes_empty_network_config" {
  command = plan

  variables {
    network_mode       = "create"
    private_subnet_ids = ["subnet-1", "subnet-2", "subnet-3"]
    public_subnet_ids  = ["subnet-4", "subnet-5", "subnet-6"]
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["network_mode"] == "create"
    error_message = "in create mode the cluster Secret must carry network_mode=create (always set, so a generator can select on it unconditionally)"
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "network/private-subnet-ids")
    error_message = "in create mode no network/private-subnet-ids annotation must be published — a create cluster discovers subnets by tag"
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "network/public-subnet-ids")
    error_message = "in create mode no network/public-subnet-ids annotation must be published"
  }

  assert {
    condition     = kubernetes_config_map_v1.network_config.data["network_mode"] == "create"
    error_message = "the kube-system/network-config ConfigMap must record network_mode=create"
  }

  assert {
    condition     = kubernetes_config_map_v1.network_config.data["private_subnet_ids"] == "" && kubernetes_config_map_v1.network_config.data["public_subnet_ids"] == ""
    error_message = "in create mode both network-config subnet CSVs must be empty — the Kyverno policy needs no explicit injection, but the ConfigMap must still exist so the record states create rather than leaving the mode to be inferred from absence"
  }
}

# ── network mode adopt: Secret carries network_mode=adopt + private subnet ──
# annotation (Karpenter via addons-operations-kustomize), never the public one
# (nothing reads it). network-config ConfigMap carries both populated CSVs for
# Kyverno scheme-aware LB injection. Explicit subnet IDs because RAM hides owner
# subnet tags from participant accounts.
run "adopt_mode_publishes_both_subnet_csvs" {
  command = plan

  variables {
    network_mode       = "adopt"
    private_subnet_ids = ["subnet-0aaa", "subnet-0bbb", "subnet-0ccc"]
    public_subnet_ids  = ["subnet-0ddd", "subnet-0eee", "subnet-0fff"]
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["network_mode"] == "adopt"
    error_message = "in adopt mode the cluster Secret must carry network_mode=adopt"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].annotations["network/private-subnet-ids"] == "subnet-0aaa,subnet-0bbb,subnet-0ccc"
    error_message = "adopt mode must publish the private subnet IDs as a comma-joined Secret annotation for Karpenter"
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].annotations), "network/public-subnet-ids")
    error_message = "adopt mode must NOT publish network/public-subnet-ids on the Secret — Kyverno reads the ConfigMap, and nothing else reads a public annotation"
  }

  assert {
    condition     = kubernetes_config_map_v1.network_config.data["private_subnet_ids"] == "subnet-0aaa,subnet-0bbb,subnet-0ccc"
    error_message = "the network-config ConfigMap must carry the populated private subnet CSV in adopt mode"
  }

  assert {
    condition     = kubernetes_config_map_v1.network_config.data["public_subnet_ids"] == "subnet-0ddd,subnet-0eee,subnet-0fff"
    error_message = "the network-config ConfigMap must carry the populated public subnet CSV in adopt mode"
  }
}

# ── observability tier: always-set, both values ────────────────────────────────
# The label is what the eks-gitops generators select on to decide whether a
# cluster gets the in-cluster LGTM stack or CloudWatch alone. It is unconditional
# for the same reason network_mode is: a generator matches a VALUE, it cannot
# branch on a key's absence, so a conditional label would make every full-tier
# generator silently match nothing on a cluster that simply predates it.
run "floor_tier_is_labelled" {
  command = plan

  variables {
    observability_tier = "floor"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["observability/tier"] == "floor"
    error_message = "a floor cluster's Secret must carry observability/tier=floor — the label is always set, never omitted"
  }
}

run "full_tier_is_labelled" {
  command = plan

  variables {
    observability_tier = "full"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["observability/tier"] == "full"
    error_message = "a full cluster's Secret must carry observability/tier=full"
  }
}

# Born light. A vended cluster that never says otherwise gets the cheap tier;
# opting up is a deliberate act, and every existing cluster pins full explicitly
# rather than relying on this.
run "tier_defaults_to_floor" {
  command = plan

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["observability/tier"] == "floor"
    error_message = "observability_tier must default to floor so a new cluster is born light"
  }
}

# ── tenants repo unset (default): no deploy key, no key pair and no repository ──
# Secret exist, so a cluster that pulls no private tenants repo holds no
# credential for one.
run "no_tenants_repo_creates_no_deploy_key_or_credential" {
  command = plan

  assert {
    condition     = length(github_repository_deploy_key.argocd_tenants) == 0 && length(tls_private_key.argocd_tenants) == 0 && length(kubernetes_secret_v1.argocd_tenants_repo) == 0
    error_message = "with tenants_repo_url unset, cluster-bootstrap must create no deploy key, key pair or ArgoCD repository Secret"
  }
}

# ── tenants repo as an SSH URL: ArgoCD's deploy key is read-only, named for the ──
# cluster and registered on the repository and owner the URL names, and the
# repository Secret ArgoCD reads carries that same URL. A key with write access
# would let anyone who reads the cluster's ArgoCD Secret push to the tenants
# repo; a wrong owner would register the key on another account's repository of
# the same name.
run "tenants_repo_ssh_url_registers_a_read_only_deploy_key" {
  command = plan

  variables {
    tenants_repo_url = "git@github.com:nanohype/tenants.git"
  }

  assert {
    condition     = github_repository_deploy_key.argocd_tenants[0].read_only == true
    error_message = "ArgoCD's deploy key on the tenants repo must be read-only"
  }

  assert {
    condition     = github_repository_deploy_key.argocd_tenants[0].repository == "tenants" && local.tenants_repo_owner == "nanohype"
    error_message = "git@github.com:nanohype/tenants.git must register the key on repository tenants with the github provider's owner nanohype"
  }

  assert {
    condition     = github_repository_deploy_key.argocd_tenants[0].title == "argocd-staging-platform-ro"
    error_message = "the deploy key's title must name the cluster (argocd-<cluster_name>-ro), so each cluster's key can be found and revoked on its own"
  }

  assert {
    condition     = tls_private_key.argocd_tenants[0].algorithm == "ED25519"
    error_message = "the deploy key pair must be ED25519"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_tenants_repo[0].data["url"] == "git@github.com:nanohype/tenants.git" && kubernetes_secret_v1.argocd_tenants_repo[0].data["type"] == "git"
    error_message = "ArgoCD's repository Secret must carry the tenants repo URL as a git repository"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_tenants_repo[0].metadata[0].labels["argocd.argoproj.io/secret-type"] == "repository" && kubernetes_secret_v1.argocd_tenants_repo[0].metadata[0].namespace == "argocd"
    error_message = "the repository Secret must be labelled argocd.argoproj.io/secret-type=repository in ArgoCD's namespace, or ArgoCD never reads it"
  }
}

# ── Hubble's certificates come from certgen in the cluster, not from the render. ──
# eks-gitops' addons-networking issues them the same way from its first sync on,
# and on the hub, which nothing reconciles, certgen is what renews them.
run "hubble_certificates_are_issued_in_the_cluster" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.cilium.values[0]).hubble.tls.auto.method == "cronJob"
    error_message = "Cilium's bootstrap values must set hubble.tls.auto.method = cronJob, as eks-gitops' addons-networking does"
  }
}

# ── The Cilium reconciler Job runs once per cluster. ──
# The kubernetes provider drops a Job it can no longer find from state. With a
# TTL, the TTL controller deleted the finished Job an hour after it ran, and the
# next apply created it again: CoreDNS and the EBS CSI driver restarted on every
# apply more than an hour after the last, and every drift plan reported a create.
run "the_reconciler_job_is_kept_after_it_finishes" {
  command = plan

  assert {
    condition     = kubernetes_job_v1.restart_pre_cilium_addons.spec[0].ttl_seconds_after_finished == null
    error_message = "the reconciler Job must set no ttl_seconds_after_finished: once the TTL controller deletes it, the provider drops it from state and the next apply runs every restart again"
  }
}

# ── tenants repo as an HTTPS URL: the same repository and owner as the SSH form. ──
run "tenants_repo_https_url_names_the_same_repository" {
  command = plan

  variables {
    tenants_repo_url = "https://github.com/nanohype/tenants.git"
  }

  assert {
    condition     = github_repository_deploy_key.argocd_tenants[0].repository == "tenants" && local.tenants_repo_owner == "nanohype"
    error_message = "https://github.com/nanohype/tenants.git must register the key on repository tenants with the github provider's owner nanohype"
  }
}

# ── the Envoy AI Gateway seeds ──
#
# eks-gitops' catalog reads each seed by name through its one ClusterSecretStore,
# so the names are the contract: <cluster_name>-ai-gateway-mcp-session-seed and
# <cluster_name>-ai-gateway-file-id-seed, the cluster_name the cluster Secret is
# labelled with. A seed is made once and never rotated in place, so the value goes
# through secret_string_wo, which state never holds, at a version pinned to 1,
# which no apply moves.
run "an_agent_platform_cluster_gets_both_ai_gateway_seeds" {
  command = plan

  assert {
    condition     = toset(keys(aws_secretsmanager_secret.ai_gateway_seed)) == toset(["mcp-session", "file-id"])
    error_message = "a cluster labelled eks-agent-platform/enabled must get exactly the MCP session seed and the file id seed"
  }

  assert {
    condition = (
      aws_secretsmanager_secret.ai_gateway_seed["mcp-session"].name == "${var.cluster_name}-ai-gateway-mcp-session-seed" &&
      aws_secretsmanager_secret.ai_gateway_seed["file-id"].name == "${var.cluster_name}-ai-gateway-file-id-seed"
    )
    error_message = "each seed must be named <cluster_name>-ai-gateway-<seed>-seed, the name the catalog's ExternalSecrets read"
  }

  assert {
    condition     = kubernetes_secret_v1.argocd_cluster.metadata[0].labels["cluster_name"] == var.cluster_name
    error_message = "the seeds are named for the cluster_name the cluster Secret is labelled with, so the two must be one value"
  }

  assert {
    condition     = alltrue([for s in aws_secretsmanager_secret.ai_gateway_seed : s.recovery_window_in_days == 0])
    error_message = "a seed must have no recovery window, as the catalog's other cluster-scoped secrets, so a rebuilt cluster can recreate it under the same name"
  }

  assert {
    condition     = alltrue([for v in aws_secretsmanager_secret_version.ai_gateway_seed : v.secret_string == null && v.secret_string_wo_version == 1])
    error_message = "each seed must be written through secret_string_wo at version 1, so it never reaches state and no apply rewrites it"
  }
}

run "a_cluster_without_the_agent_platform_gets_no_seeds" {
  command = plan

  variables {
    enable_agent_platform = false
  }

  assert {
    condition     = length(aws_secretsmanager_secret.ai_gateway_seed) == 0 && length(aws_secretsmanager_secret_version.ai_gateway_seed) == 0
    error_message = "a cluster that leaves the agent platform off reads no gateway seed, so it must get none"
  }

  assert {
    condition     = !contains(keys(kubernetes_secret_v1.argocd_cluster.metadata[0].labels), "eks-agent-platform/enabled")
    error_message = "the seeds and the eks-agent-platform/enabled label share one switch"
  }
}

# ── Argo CD sync impersonation: every project names its identity ──
#
# Once application.sync.impersonation.enabled is on, a sync whose AppProject names no
# ServiceAccount for its destination fails, in every project in the cluster. These
# runs hold every project this component declares to an identity for every
# destination it allows, while the switch is still off, so turning it on cannot
# strand the platform's own Applications.

run "every_argocd_project_names_an_identity_for_each_destination" {
  command = plan

  assert {
    condition = length(kubectl_manifest.argocd_project) > 0 && alltrue([
      for name, m in kubectl_manifest.argocd_project :
      length(try(yamldecode(m.yaml_body).spec.destinationServiceAccounts, [])) > 0
    ])
    error_message = "An AppProject this component declares names no destinationServiceAccounts. With sync impersonation on and enforced, every Application in it fails to sync."
  }

  assert {
    condition = alltrue(flatten([
      for name, m in kubectl_manifest.argocd_project : [
        for d in yamldecode(m.yaml_body).spec.destinations : anytrue([
          for e in try(yamldecode(m.yaml_body).spec.destinationServiceAccounts, []) :
          e.server == d.server && (e.namespace == "*" || e.namespace == d.namespace)
        ])
      ]
    ]))
    error_message = "An AppProject allows a destination that none of its destinationServiceAccounts covers, so a sync there fails once impersonation is on."
  }

  assert {
    condition = alltrue(flatten([
      for name, m in kubectl_manifest.argocd_project : [
        for e in try(yamldecode(m.yaml_body).spec.destinationServiceAccounts, []) :
        trimspace(e.defaultServiceAccount) != "" && length(regexall("[!*\\[\\]{}\\\\/ ]", e.defaultServiceAccount)) == 0
      ]
    ]))
    error_message = "A destinationServiceAccounts entry names an empty ServiceAccount, or one with a character Argo CD refuses (!*[]{}\\/ or a space)."
  }
}

# A tenant's Application in the shared platform project syncs as its own Platform's
# identity. Argo CD takes the first matching entry, so tenants-* comes first, and it
# names the operator's ServiceAccount without a namespace, so it resolves in the
# tenant's own. The add-ons' catch-all comes after it, written <namespace>:<name>, so
# it resolves to this component's ServiceAccount for any destination, an empty one
# included.
run "the_platform_project_syncs_tenants_as_their_own_identity" {
  command = plan

  assert {
    condition = (
      yamldecode(kubectl_manifest.argocd_project["platform"].yaml_body).spec.destinationServiceAccounts[0].namespace == "tenants-*" &&
      yamldecode(kubectl_manifest.argocd_project["platform"].yaml_body).spec.destinationServiceAccounts[0].defaultServiceAccount == "argocd-sync"
    )
    error_message = "The platform project's first entry must map tenants-* to argocd-sync, the operator's identity in each tenant namespace. Behind the catch-all, or written with a namespace, a tenant's Application would sync as the platform's identity."
  }

  assert {
    condition = (
      length(yamldecode(kubectl_manifest.argocd_project["platform"].yaml_body).spec.destinationServiceAccounts) == 2 &&
      yamldecode(kubectl_manifest.argocd_project["platform"].yaml_body).spec.destinationServiceAccounts[1].namespace == "*" &&
      yamldecode(kubectl_manifest.argocd_project["platform"].yaml_body).spec.destinationServiceAccounts[1].defaultServiceAccount == "${kubernetes_service_account_v1.argocd_platform_sync.metadata[0].namespace}:${kubernetes_service_account_v1.argocd_platform_sync.metadata[0].name}"
    )
    error_message = "The platform project's last entry must be the catch-all, namespace *, naming this component's argocd-platform-sync ServiceAccount with its namespace."
  }

  assert {
    condition = (
      kubernetes_cluster_role_binding_v1.argocd_platform_sync.subject[0].name == kubernetes_service_account_v1.argocd_platform_sync.metadata[0].name &&
      kubernetes_cluster_role_binding_v1.argocd_platform_sync.subject[0].namespace == kubernetes_service_account_v1.argocd_platform_sync.metadata[0].namespace
    )
    error_message = "argocd-platform-sync must be bound: an identity with no grants fails every add-on's sync once impersonation is on."
  }
}

# app-of-apps syncs through a project this component declares, never Argo CD's own
# default project, which names no identity and admits anything. Its project admits
# ApplicationSets alone, from the gitops repository, and its identity holds no
# wildcard.
run "every_application_syncs_through_a_declared_project" {
  command = plan

  assert {
    condition     = contains(keys(kubectl_manifest.argocd_project), yamldecode(kubectl_manifest.app_of_apps.yaml_body).spec.project)
    error_message = "app-of-apps syncs through a project this component does not declare, so nothing here holds it to an identity."
  }

  assert {
    condition = (
      yamldecode(kubectl_manifest.argocd_project["app-of-apps"].yaml_body).spec.sourceRepos == [var.gitops_repo_url] &&
      length(yamldecode(kubectl_manifest.argocd_project["app-of-apps"].yaml_body).spec.clusterResourceWhitelist) == 0 &&
      yamldecode(kubectl_manifest.argocd_project["app-of-apps"].yaml_body).spec.namespaceResourceWhitelist == [{ group = "argoproj.io", kind = "ApplicationSet" }]
    )
    error_message = "The app-of-apps project must admit ApplicationSets alone, from the gitops repository, and no cluster-scoped kind."
  }

  assert {
    condition = alltrue([
      for r in kubernetes_role_v1.argocd_app_of_apps_sync.rule :
      !contains(r.verbs, "*") && !contains(r.resources, "*") && !contains(r.api_groups, "*")
    ])
    error_message = "app-of-apps' identity holds a wildcard; it writes ApplicationSets and reads their events, and nothing more."
  }
}

# argocd-server reads live objects as the sync identity once the switch is on, so it
# may impersonate exactly the identities the projects name: one a project adds without
# this grant breaks the UI's views of its Applications, and one granted here that no
# project names is a right nothing uses.
run "argocd_server_may_impersonate_only_the_sync_identities" {
  command = plan

  variables {
    argocd_sync_impersonation_enabled = true
  }

  assert {
    condition = (
      length(kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule) == 1 &&
      kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule[0].verbs == tolist(["impersonate"]) &&
      kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule[0].resources == tolist(["serviceaccounts"]) &&
      toset(kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule[0].resource_names) == toset(flatten([
        for name, m in kubectl_manifest.argocd_project : [
          for e in yamldecode(m.yaml_body).spec.destinationServiceAccounts :
          element(split(":", e.defaultServiceAccount), length(split(":", e.defaultServiceAccount)) - 1)
        ]
      ]))
    )
    error_message = "argocd-server's impersonate grant must name exactly the ServiceAccounts the projects name, and grant nothing else."
  }
}

# portal-tenants: on a cluster wired to the tenants repository, eks-gitops'
# portal-tenants Applications get a project of their own. It admits the tenant
# chart's eight kinds, from that repository alone, with Tenant the only
# cluster-scoped one, into eks-agent-platform alone. A sync through it runs as an
# identity that can write the namespaced kinds in eks-agent-platform, and
# Tenants, and nothing else.
run "the_portal_tenants_project_admits_only_the_tenant_charts_kinds" {
  command = plan

  variables {
    tenants_repo_url = "git@github.com:nanohype/tenants.git"
  }

  assert {
    condition = (
      yamldecode(kubectl_manifest.argocd_project["portal-tenants"].yaml_body).spec.sourceRepos == ["git@github.com:nanohype/tenants.git"] &&
      yamldecode(kubectl_manifest.argocd_project["portal-tenants"].yaml_body).spec.clusterResourceWhitelist == [{ group = "platform.nanohype.dev", kind = "Tenant" }]
    )
    error_message = "The portal-tenants project must take sources from the tenants repository alone, and admit Tenant as its only cluster-scoped kind."
  }

  assert {
    condition = toset([for k in yamldecode(kubectl_manifest.argocd_project["portal-tenants"].yaml_body).spec.namespaceResourceWhitelist : "${k.group}/${k.kind}"]) == toset([
      "platform.nanohype.dev/Platform",
      "governance.nanohype.dev/BudgetPolicy",
      "governance.nanohype.dev/EvalSuite",
      "governance.nanohype.dev/SLOPolicy",
      "agents.nanohype.dev/ModelGateway",
      "agents.nanohype.dev/AgentFleet",
      "agents.nanohype.dev/SandboxPool",
    ])
    error_message = "The portal-tenants project must admit exactly the tenant chart's seven namespaced kinds."
  }

  assert {
    condition = (
      [for d in yamldecode(kubectl_manifest.argocd_project["portal-tenants"].yaml_body).spec.destinations : "${d.server} ${d.namespace}"] == ["https://kubernetes.default.svc eks-agent-platform"] &&
      [for e in yamldecode(kubectl_manifest.argocd_project["portal-tenants"].yaml_body).spec.destinationServiceAccounts : "${e.server} ${e.namespace} ${e.defaultServiceAccount}"] == ["https://kubernetes.default.svc eks-agent-platform argocd:argocd-portal-tenants-sync"]
    )
    error_message = "The portal-tenants project must admit eks-agent-platform alone, and sync there as argocd-portal-tenants-sync."
  }

  # The namespaced kinds through a Role in eks-agent-platform, with exactly the
  # verbs a sync uses.
  assert {
    condition = (
      kubernetes_role_v1.argocd_portal_tenants_sync[0].metadata[0].namespace == "eks-agent-platform" &&
      toset(flatten([
        for r in kubernetes_role_v1.argocd_portal_tenants_sync[0].rule : [for res in r.resources : "${one(r.api_groups)}/${res}"]
        ])) == toset([
        "platform.nanohype.dev/platforms",
        "governance.nanohype.dev/budgetpolicies",
        "governance.nanohype.dev/evalsuites",
        "governance.nanohype.dev/slopolicies",
        "agents.nanohype.dev/modelgateways",
        "agents.nanohype.dev/agentfleets",
        "agents.nanohype.dev/sandboxpools",
      ]) &&
      alltrue([
        for r in kubernetes_role_v1.argocd_portal_tenants_sync[0].rule :
        length(r.api_groups) == 1 && toset(r.verbs) == toset(["get", "list", "watch", "create", "update", "patch", "delete"])
      ])
    )
    error_message = "argocd-portal-tenants-sync's Role must sit in eks-agent-platform and hold the tenant chart's seven namespaced resources, each with get, list, watch, create, update, patch and delete, and nothing else."
  }

  # Tenant alone through the ClusterRole, with the same verbs.
  assert {
    condition = (
      length(kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].rule) == 1 &&
      tolist(kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].rule[0].api_groups) == tolist(["platform.nanohype.dev"]) &&
      tolist(kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].rule[0].resources) == tolist(["tenants"]) &&
      toset(kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].rule[0].verbs) == toset(["get", "list", "watch", "create", "update", "patch", "delete"])
    )
    error_message = "argocd-portal-tenants-sync's ClusterRole must hold Tenants alone, with get, list, watch, create, update, patch and delete."
  }

  assert {
    condition = (
      kubernetes_role_binding_v1.argocd_portal_tenants_sync[0].metadata[0].namespace == "eks-agent-platform" &&
      kubernetes_role_binding_v1.argocd_portal_tenants_sync[0].role_ref[0].kind == "Role" &&
      kubernetes_role_binding_v1.argocd_portal_tenants_sync[0].role_ref[0].name == kubernetes_role_v1.argocd_portal_tenants_sync[0].metadata[0].name &&
      kubernetes_role_binding_v1.argocd_portal_tenants_sync[0].subject[0].name == "argocd-portal-tenants-sync" &&
      kubernetes_role_binding_v1.argocd_portal_tenants_sync[0].subject[0].namespace == "argocd" &&
      kubernetes_cluster_role_binding_v1.argocd_portal_tenants_sync[0].role_ref[0].name == kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].metadata[0].name &&
      kubernetes_cluster_role_binding_v1.argocd_portal_tenants_sync[0].subject[0].name == "argocd-portal-tenants-sync" &&
      kubernetes_cluster_role_binding_v1.argocd_portal_tenants_sync[0].subject[0].namespace == "argocd"
    )
    error_message = "argocd-portal-tenants-sync must be bound to its Role in eks-agent-platform and to its ClusterRole: an identity with no grants fails every portal-tenants sync once impersonation is on."
  }

  # The Role needs eks-agent-platform before the operator's Application creates
  # it. It is applied by name alone, server-side, and never deleted: the
  # operator's Application owns its labels, and the operator what it holds.
  assert {
    condition = (
      yamldecode(kubectl_manifest.portal_tenants_namespace[0].yaml_body).kind == "Namespace" &&
      yamldecode(kubectl_manifest.portal_tenants_namespace[0].yaml_body).metadata == { name = "eks-agent-platform" } &&
      kubectl_manifest.portal_tenants_namespace[0].apply_only == true &&
      kubectl_manifest.portal_tenants_namespace[0].server_side_apply == true
    )
    error_message = "eks-agent-platform must be applied by name alone, server-side, and never deleted, so the operator's Application keeps its labels and nothing here can take the operator down with it."
  }
}

# A cluster that pulls no tenants repository runs no portal-tenants Application,
# so it holds no project, no identity and no grant for one.
run "no_tenants_repo_declares_no_portal_tenants_project" {
  command = plan

  assert {
    condition = (
      !contains(keys(kubectl_manifest.argocd_project), "portal-tenants") &&
      length(kubernetes_service_account_v1.argocd_portal_tenants_sync) == 0 &&
      length(kubectl_manifest.portal_tenants_namespace) == 0 &&
      length(kubernetes_role_v1.argocd_portal_tenants_sync) == 0 &&
      length(kubernetes_role_binding_v1.argocd_portal_tenants_sync) == 0 &&
      length(kubernetes_cluster_role_v1.argocd_portal_tenants_sync) == 0 &&
      length(kubernetes_cluster_role_binding_v1.argocd_portal_tenants_sync) == 0
    )
    error_message = "With tenants_repo_url unset, cluster-bootstrap must declare no portal-tenants project and create no identity or grant for it."
  }
}

# On a wired cluster, argocd-server may impersonate portal-tenants' identity too,
# and still nothing the projects do not name.
run "argocd_server_may_impersonate_the_portal_tenants_identity" {
  command = plan

  variables {
    tenants_repo_url                  = "git@github.com:nanohype/tenants.git"
    argocd_sync_impersonation_enabled = true
  }

  assert {
    condition = (
      contains(kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule[0].resource_names, "argocd-portal-tenants-sync") &&
      toset(kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].rule[0].resource_names) == toset(flatten([
        for name, m in kubectl_manifest.argocd_project : [
          for e in yamldecode(m.yaml_body).spec.destinationServiceAccounts :
          element(split(":", e.defaultServiceAccount), length(split(":", e.defaultServiceAccount)) - 1)
        ]
      ]))
    )
    error_message = "On a cluster wired to the tenants repository, argocd-server's impersonate grant must name argocd-portal-tenants-sync with the other sync identities, and nothing the projects do not name."
  }
}

# The switch ships off, and enforcement is written out on. Off, argocd-server holds
# no impersonate grant: nothing impersonates, so the grant would be a right nothing
# uses.
run "sync_impersonation_is_off_by_default" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.argocd.values[0]).configs.cm["application.sync.impersonation.enabled"] == "false"
    error_message = "Sync impersonation must default to off: it covers every Application in the cluster, and turns on only by docs/runbooks.md, RB-010."
  }

  assert {
    condition     = yamldecode(helm_release.argocd.values[0]).configs.cm["application.sync.impersonation.enforced"] == "true"
    error_message = "Enforcement must stay on, so a project with no matching identity fails its sync instead of falling back to the controller's rights."
  }

  assert {
    condition = (
      length(kubernetes_cluster_role_v1.argocd_server_sync_impersonation) == 0 &&
      length(kubernetes_cluster_role_binding_v1.argocd_server_sync_impersonation) == 0
    )
    error_message = "argocd-server's impersonate grant must not exist while the switch is off."
  }
}

run "sync_impersonation_turns_on_enforced" {
  command = plan

  variables {
    argocd_sync_impersonation_enabled = true
  }

  assert {
    condition = (
      yamldecode(helm_release.argocd.values[0]).configs.cm["application.sync.impersonation.enabled"] == "true" &&
      yamldecode(helm_release.argocd.values[0]).configs.cm["application.sync.impersonation.enforced"] == "true"
    )
    error_message = "argocd_sync_impersonation_enabled = true must turn impersonation on, with enforcement on."
  }

  assert {
    condition = (
      length(kubernetes_cluster_role_v1.argocd_server_sync_impersonation) == 1 &&
      kubernetes_cluster_role_binding_v1.argocd_server_sync_impersonation[0].role_ref[0].name == kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].metadata[0].name &&
      kubernetes_cluster_role_binding_v1.argocd_server_sync_impersonation[0].subject[0].name == "argocd-server" &&
      kubernetes_cluster_role_binding_v1.argocd_server_sync_impersonation[0].subject[0].namespace == "argocd"
    )
    error_message = "With the switch on, argocd-server (argocd/argocd-server) must be bound to its impersonate grant, or every live view fails."
  }
}
