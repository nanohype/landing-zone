################################################################################
# Argo CD projects, and the identities their syncs run as
#
# Without sync impersonation, Argo CD syncs every Application with its application
# controller's own rights: `*` on `*`, the chart's controller ClusterRole. With it
# on (application.sync.impersonation.enabled in argocd-cm, which
# var.argocd_sync_impersonation_enabled sets), a sync runs as the ServiceAccount its
# AppProject's destinationServiceAccounts names for the Application's destination.
# Kubernetes' escalation check then holds every Role and binding the sync writes
# within that identity's own grants.
#
# The switch covers every Application in the cluster, and with enforcement on, as it
# is by default and as argocd-cm sets it here, a sync whose project names no
# matching entry fails. So every project declared here names an identity for every
# destination it allows, whether the switch is on or not: Argo CD ignores the
# entries while it is off. tests/cluster-bootstrap.tftest.hcl fails on a project
# that names none, and docs/runbooks.md, RB-010, says when the switch may go on.
#
# How Argo CD v3.6.4 reads the entries (util/settings/impersonation.go):
#   - the first entry whose server and namespace globs match the Application's
#     destination wins, and its namespace glob is matched against the destination
#     namespace as written, which may be empty;
#   - a ServiceAccount written <namespace>:<name> is taken as written;
#   - one written without a namespace resolves in the destination namespace.
################################################################################

locals {
  argocd_namespace         = "argocd"
  argocd_in_cluster_server = "https://kubernetes.default.svc"

  # A tenant's identity: the ServiceAccount the eks-agent-platform operator writes
  # and binds in each tenants-<platform> namespace, from the release carrying EAP
  # #409. It is named without a namespace, so Argo CD resolves it in the
  # Application's destination namespace, the tenant's own.
  argocd_tenant_sync_service_account = "argocd-sync"

  # This component's identities, in Argo CD's namespace.
  argocd_platform_sync_service_account       = "argocd-platform-sync"
  argocd_app_of_apps_sync_service_account    = "argocd-app-of-apps-sync"
  argocd_portal_tenants_sync_service_account = "argocd-portal-tenants-sync"

  # What the portal commits to the tenants repository: eks-agent-platform's
  # charts/tenant, rendered once per tenant. Its Tenant is cluster-scoped; the
  # rest live in the tenant's control-plane namespace. Each carries the plural
  # its CRD declares, which RBAC names.
  portal_tenants_cluster_kinds = [
    { group = "platform.nanohype.dev", kind = "Tenant", resource = "tenants" },
  ]
  portal_tenants_namespaced_kinds = [
    { group = "platform.nanohype.dev", kind = "Platform", resource = "platforms" },
    { group = "governance.nanohype.dev", kind = "BudgetPolicy", resource = "budgetpolicies" },
    { group = "governance.nanohype.dev", kind = "EvalSuite", resource = "evalsuites" },
    { group = "governance.nanohype.dev", kind = "SLOPolicy", resource = "slopolicies" },
    { group = "agents.nanohype.dev", kind = "ModelGateway", resource = "modelgateways" },
    { group = "agents.nanohype.dev", kind = "AgentFleet", resource = "agentfleets" },
    { group = "agents.nanohype.dev", kind = "SandboxPool", resource = "sandboxpools" },
  ]

  # Where the portal's commits land: the chart's control-plane namespace in its
  # shared tier, its default controlPlaneNamespace. Its dedicated tier's
  # eap-tenant-<tenant> namespaces are not admitted. A tenant moved to that tier
  # needs its namespace admitted here, and the identity bound in it, first.
  portal_tenants_namespace = "eks-agent-platform"

  # What a sync does with each of those kinds: read and diff it, then create,
  # update, patch or prune it.
  portal_tenants_sync_verbs = ["get", "list", "watch", "create", "update", "patch", "delete"]

  # Every AppProject this component declares, by name. The specs are written in
  # full here, so the test reads exactly what reaches the cluster.
  argocd_projects = { for name, spec in local.argocd_project_specs : name => spec if name != "portal-tenants" || local.wire_tenants_repo }

  argocd_project_specs = {
    # The catalog's add-ons sync through this project, and so do tenants on the
    # default ApplicationSet path.
    platform = {
      description = "Platform infrastructure addons"
      sourceRepos = ["*"]
      destinations = [{
        server    = local.argocd_in_cluster_server
        namespace = "*"
      }]
      clusterResourceWhitelist = [{
        group = "*"
        kind  = "*"
      }]
      destinationServiceAccounts = [
        # First, so it wins for a tenant's namespace: a tenant's Application syncs
        # as its own Platform's identity, never the platform's.
        {
          server                = local.argocd_in_cluster_server
          namespace             = "tenants-*"
          defaultServiceAccount = local.argocd_tenant_sync_service_account
        },
        # Then every other destination, an empty namespace included: the add-ons,
        # and portal-tenants until eks-gitops moves it to its own project below. It
        # names no destination namespace, so `tenants-*` cannot match it and this
        # entry does.
        {
          server                = local.argocd_in_cluster_server
          namespace             = "*"
          defaultServiceAccount = "${local.argocd_namespace}:${local.argocd_platform_sync_service_account}"
        },
      ]
    }

    # The app-of-apps Application alone. It syncs the top level of eks-gitops'
    # applicationsets/ directory, without recursing, into Argo CD's namespace, and
    # that level holds ApplicationSets and nothing else. The project admits that
    # one kind from that one repository, so a sync that writes anything else fails
    # here, before any identity is asked.
    app-of-apps = {
      description = "app-of-apps: eks-gitops' ApplicationSets, into Argo CD's namespace"
      sourceRepos = [var.gitops_repo_url]
      destinations = [{
        server    = local.argocd_in_cluster_server
        namespace = local.argocd_namespace
      }]
      clusterResourceWhitelist   = []
      namespaceResourceWhitelist = [{ group = "argoproj.io", kind = "ApplicationSet" }]
      destinationServiceAccounts = [{
        server                = local.argocd_in_cluster_server
        namespace             = local.argocd_namespace
        defaultServiceAccount = "${local.argocd_namespace}:${local.argocd_app_of_apps_sync_service_account}"
      }]
    }

    # eks-gitops' portal-tenants Applications, on a cluster wired to the tenants
    # repository: what the portal commits there, from that one repository. The
    # project admits the tenant chart's kinds alone, Tenant the only cluster-scoped
    # one, into eks-agent-platform alone, and a sync runs as an identity that can
    # write those kinds there, and Tenants, and nothing else. The Applications
    # must name eks-agent-platform as their destination namespace: Argo CD matches
    # an Application's own destination, an empty namespace included, against the
    # project's destinations and its destinationServiceAccounts.
    portal-tenants = {
      description = "portal-tenants: the tenant manifests the portal commits"
      sourceRepos = [var.tenants_repo_url]
      destinations = [{
        server    = local.argocd_in_cluster_server
        namespace = local.portal_tenants_namespace
      }]
      clusterResourceWhitelist   = [for k in local.portal_tenants_cluster_kinds : { group = k.group, kind = k.kind }]
      namespaceResourceWhitelist = [for k in local.portal_tenants_namespaced_kinds : { group = k.group, kind = k.kind }]
      destinationServiceAccounts = [{
        server                = local.argocd_in_cluster_server
        namespace             = local.portal_tenants_namespace
        defaultServiceAccount = "${local.argocd_namespace}:${local.argocd_portal_tenants_sync_service_account}"
      }]
    }
  }
}

resource "kubectl_manifest" "argocd_project" {
  for_each = local.argocd_projects

  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "AppProject"
    metadata = {
      name      = each.key
      namespace = local.argocd_namespace
    }
    spec = each.value
  })

  depends_on = [
    helm_release.argocd,
    kubernetes_service_account_v1.argocd_platform_sync,
    kubernetes_service_account_v1.argocd_app_of_apps_sync,
    kubernetes_service_account_v1.argocd_portal_tenants_sync,
  ]
}

moved {
  from = kubectl_manifest.platform_project
  to   = kubectl_manifest.argocd_project["platform"]
}

################################################################################
# The platform's identity: cluster-admin, and why
#
# That is as tight as the catalog allows. Kubernetes lets an identity write a
# Role, a ClusterRole or a binding only when it holds every permission granted, or
# the `bind` or `escalate` verb, which come to the same thing. The catalog grants
# cluster-wide rights to its own controllers: Velero's chart (12.2.5) binds its
# server to cluster-admin itself, under its default rbac.clusterAdministrator,
# which eks-gitops leaves on. It also writes CRDs, admission webhooks and
# namespaces. A narrower identity would fail those syncs once the switch is on.
#
# So the add-ons sync with what Argo CD's controller holds today. What the switch
# narrows is tenants: their Applications in the platform project sync as their own
# Platform's identity, by the project's first entry, and the operator's own
# projects name theirs.
################################################################################

resource "kubernetes_service_account_v1" "argocd_platform_sync" {
  metadata {
    name      = local.argocd_platform_sync_service_account
    namespace = local.argocd_namespace
  }

  depends_on = [helm_release.argocd]
}

resource "kubernetes_cluster_role_binding_v1" "argocd_platform_sync" {
  metadata {
    name = local.argocd_platform_sync_service_account
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argocd_platform_sync.metadata[0].name
    namespace = kubernetes_service_account_v1.argocd_platform_sync.metadata[0].namespace
  }
}

################################################################################
# app-of-apps' identity: its ApplicationSets, in Argo CD's namespace
################################################################################

resource "kubernetes_service_account_v1" "argocd_app_of_apps_sync" {
  metadata {
    name      = local.argocd_app_of_apps_sync_service_account
    namespace = local.argocd_namespace
  }

  depends_on = [helm_release.argocd]
}

resource "kubernetes_role_v1" "argocd_app_of_apps_sync" {
  metadata {
    name      = local.argocd_app_of_apps_sync_service_account
    namespace = local.argocd_namespace
  }

  # What the sync writes, prunes and diffs: the ApplicationSets.
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["applicationsets"]
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
  }

  # What Argo CD's UI reads as this identity once the switch is on: the events on
  # those ApplicationSets.
  rule {
    api_groups = [""]
    resources  = ["events"]
    verbs      = ["get", "list", "watch"]
  }

  # Argo CD's namespace exists only once its release has created it.
  depends_on = [helm_release.argocd]
}

resource "kubernetes_role_binding_v1" "argocd_app_of_apps_sync" {
  metadata {
    name      = local.argocd_app_of_apps_sync_service_account
    namespace = local.argocd_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argocd_app_of_apps_sync.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argocd_app_of_apps_sync.metadata[0].name
    namespace = kubernetes_service_account_v1.argocd_app_of_apps_sync.metadata[0].namespace
  }
}

################################################################################
# portal-tenants' identity: the tenant chart's kinds, and nothing else
#
# The namespaced kinds through a Role in eks-agent-platform, so the identity
# writes them there and nowhere else; Tenant, the one cluster-scoped kind,
# through a ClusterRole that names it alone.
################################################################################

resource "kubernetes_service_account_v1" "argocd_portal_tenants_sync" {
  count = local.wire_tenants_repo ? 1 : 0

  metadata {
    name      = local.argocd_portal_tenants_sync_service_account
    namespace = local.argocd_namespace
  }

  depends_on = [helm_release.argocd]
}

# The operator's Application creates eks-agent-platform (CreateNamespace, with
# its Pod Security labels) when Argo CD first syncs it, which is after this
# component's first apply, and the Role below needs it now. This applies it
# server-side by name alone and never deletes it: the operator's Application and
# the operator own it and everything in it. Argo CD's labels land beside the
# name, under its own field manager.
resource "kubectl_manifest" "portal_tenants_namespace" {
  count = local.wire_tenants_repo ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "Namespace"
    metadata   = { name = local.portal_tenants_namespace }
  })
  server_side_apply = true
  field_manager     = "cluster-bootstrap"
  apply_only        = true
}

resource "kubernetes_role_v1" "argocd_portal_tenants_sync" {
  count = local.wire_tenants_repo ? 1 : 0

  metadata {
    name      = local.argocd_portal_tenants_sync_service_account
    namespace = local.portal_tenants_namespace
  }

  # One rule per API group.
  dynamic "rule" {
    for_each = { for k in local.portal_tenants_namespaced_kinds : k.group => k.resource... }
    content {
      api_groups = [rule.key]
      resources  = sort(rule.value)
      verbs      = local.portal_tenants_sync_verbs
    }
  }

  depends_on = [kubectl_manifest.portal_tenants_namespace]
}

resource "kubernetes_role_binding_v1" "argocd_portal_tenants_sync" {
  count = local.wire_tenants_repo ? 1 : 0

  metadata {
    name      = local.argocd_portal_tenants_sync_service_account
    namespace = local.portal_tenants_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argocd_portal_tenants_sync[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argocd_portal_tenants_sync[0].metadata[0].name
    namespace = kubernetes_service_account_v1.argocd_portal_tenants_sync[0].metadata[0].namespace
  }
}

resource "kubernetes_cluster_role_v1" "argocd_portal_tenants_sync" {
  count = local.wire_tenants_repo ? 1 : 0

  metadata {
    name = local.argocd_portal_tenants_sync_service_account
  }

  dynamic "rule" {
    for_each = { for k in local.portal_tenants_cluster_kinds : k.group => k.resource... }
    content {
      api_groups = [rule.key]
      resources  = sort(rule.value)
      verbs      = local.portal_tenants_sync_verbs
    }
  }
}

resource "kubernetes_cluster_role_binding_v1" "argocd_portal_tenants_sync" {
  count = local.wire_tenants_repo ? 1 : 0

  metadata {
    name = local.argocd_portal_tenants_sync_service_account
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.argocd_portal_tenants_sync[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argocd_portal_tenants_sync[0].metadata[0].name
    namespace = kubernetes_service_account_v1.argocd_portal_tenants_sync[0].metadata[0].namespace
  }
}

################################################################################
# argocd-server may impersonate the sync identities, and nothing else
#
# Once the switch is on, argocd-server reads and acts on live objects as the same
# identity the sync uses: a resource's live manifest, its events, its pod logs,
# its actions, and a patch or delete from the UI (getApplicationClusterConfig in
# server/application/application.go at v3.6.4). Kubernetes lets it act as a
# ServiceAccount only with `impersonate` on that ServiceAccount, and the chart's
# argocd-server ClusterRole grants none, so without this each of those would be
# refused. The application controller needs no grant: its ClusterRole is `*` on
# `*`. Names, not a wildcard, so the server can act as these identities alone.
#
# The grant exists only while the switch is on: off, nothing impersonates, and a
# right nothing uses is one fewer to reason about. helm_release.argocd waits for
# the binding, so turning the switch on creates the grant before argocd-cm turns
# impersonation on, and turning it off turns impersonation off before the grant
# goes.
################################################################################

resource "kubernetes_cluster_role_v1" "argocd_server_sync_impersonation" {
  count = var.argocd_sync_impersonation_enabled ? 1 : 0

  metadata {
    name = "argocd-server-sync-impersonation"
  }

  rule {
    api_groups = [""]
    resources  = ["serviceaccounts"]
    verbs      = ["impersonate"]
    resource_names = concat([
      local.argocd_tenant_sync_service_account,
      local.argocd_platform_sync_service_account,
      local.argocd_app_of_apps_sync_service_account,
    ], local.wire_tenants_repo ? [local.argocd_portal_tenants_sync_service_account] : [])
  }
}

resource "kubernetes_cluster_role_binding_v1" "argocd_server_sync_impersonation" {
  count = var.argocd_sync_impersonation_enabled ? 1 : 0

  metadata {
    name = "argocd-server-sync-impersonation"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.argocd_server_sync_impersonation[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "argocd-server"
    namespace = local.argocd_namespace
  }
}
