################################################################################
# Bootstrap: Cilium CNI
################################################################################

resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io/"
  chart      = "cilium"
  version    = var.cilium_version
  namespace  = "kube-system"

  values = [yamlencode({
    eni = {
      enabled = true
    }
    ipam = {
      mode = "eni"
    }
    routingMode                = "native"
    egressMasqueradeInterfaces = "eth0"
    enableIPv4Masquerade       = false
    hubble = {
      enabled = true
      # cronJob, not the chart's default helm. With helm, the chart generates
      # the Hubble CA and the server and relay certificates while it renders,
      # so every render differs. With cronJob it renders none of them: certgen
      # issues them in the cluster at install, and reissues them on the chart's
      # schedule, every fourth month. eks-gitops' addons-networking, which owns
      # Cilium from the first ArgoCD sync, issues them the same way, so that
      # sync leaves them where they are. On the hub, where nothing reconciles
      # Cilium after this install-once release, it is also what renews
      # certificates the chart issues for 365 days.
      tls = {
        auto = {
          method = "cronJob"
        }
      }
      relay = {
        enabled = true
      }
      ui = {
        enabled = true
      }
    }
    encryption = {
      enabled = true
      type    = "wireguard"
    }
    bpf = {
      preallocateMaps = true
    }
    operator = {
      replicas = var.cilium_operator_replicas
    }
  })]

  lifecycle {
    ignore_changes = all
  }
}

################################################################################
# Disable aws-node DaemonSet (Cilium replaces VPC CNI)
################################################################################

resource "kubectl_manifest" "disable_aws_node" {
  yaml_body = yamlencode({
    apiVersion = "apps/v1"
    kind       = "DaemonSet"
    metadata = {
      name      = "aws-node"
      namespace = "kube-system"
    }
    spec = {
      selector = {
        matchLabels = {
          "k8s-app" = "aws-node"
        }
      }
      template = {
        metadata = {
          labels = {
            "k8s-app" = "aws-node"
          }
        }
        spec = {
          nodeSelector = {
            "io.cilium/aws-node-enabled" = "true"
          }
          containers = [{
            name = "aws-node"
            # This DaemonSet is PARKED: the nodeSelector above matches no node, so this
            # container never schedules — the image is a required-but-inert field. Pin it to
            # an immutable no-op (never `:latest`), which also means that if a node ever did
            # carry the label, it would run pause, not a second CNI competing with Cilium.
            image = "registry.k8s.io/pause:3.10"
          }]
        }
      }
    }
  })

  force_new  = true
  depends_on = [helm_release.cilium]
}

################################################################################
# Reconcile EKS-managed addons against the new Cilium datapath
#
# The race: `lz-cluster` installs CoreDNS, `aws-ebs-csi-driver` and
# `snapshot-controller` (and other EKS managed addons) BEFORE this workspace runs,
# while VPC CNI is still the active datapath. Once Cilium takes over and
# `aws-node` is patched off (above), those pre-existing pods retain stale
# ENI-backed routes and can no longer reach the cluster service VIP (172.20.0.1) —
# manifesting as CrashLoopBackOff with errors like
# "dial tcp 172.20.0.1:443: i/o timeout".
#
# CoreDNS is the worst case and must be restarted too: its pods keep the stale
# datapath, so cluster DNS fails and everything resolving a Service name cascades
# — e.g. argocd-repo-server CrashLoops on its liveness probe and the app-of-apps
# can't render ("dns: lookup argocd-repo-server ... i/o timeout").
#
# We run an in-cluster Job (kubectl image) that, after Cilium reports Ready,
# `rollout restart`s the affected workloads (CoreDNS first, then EBS CSI and the
# CSI snapshot controller) so they're recreated against the new datapath.
#
# It runs once per cluster. Its name is the same on every apply: helm_release's
# id is the release name, so the hash in the name never changes. And the
# finished Job is kept rather than expired. The kubernetes provider drops a Job
# it can no longer find from state, so one the TTL controller deleted would be
# created again by the next apply, restarting every workload below once more,
# and every drift plan in between would report the create. A change to the
# Job's pod template replaces it, and so runs it once more.
################################################################################

resource "kubernetes_service_account_v1" "bootstrap_reconciler" {
  metadata {
    name      = "cilium-bootstrap-reconciler"
    namespace = "kube-system"
  }
  depends_on = [helm_release.cilium]
}

resource "kubernetes_cluster_role_v1" "bootstrap_reconciler" {
  metadata {
    name = "cilium-bootstrap-reconciler"
  }
  # Just enough to `kubectl rollout restart` / `rollout status` on the
  # workloads we know need reconciliation. Scoped reads on pods so
  # `rollout status` can watch pod readiness.
  rule {
    api_groups = ["apps"]
    resources  = ["daemonsets", "deployments"]
    verbs      = ["get", "list", "watch", "patch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "bootstrap_reconciler" {
  metadata {
    name = "cilium-bootstrap-reconciler"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.bootstrap_reconciler.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.bootstrap_reconciler.metadata[0].name
    namespace = kubernetes_service_account_v1.bootstrap_reconciler.metadata[0].namespace
  }
}

resource "kubernetes_job_v1" "restart_pre_cilium_addons" {
  metadata {
    # The suffix hashes helm_release.cilium.id, which is the release name, so it
    # is the same on every cluster and for every Cilium version.
    name      = "restart-pre-cilium-addons-${substr(sha1(helm_release.cilium.id), 0, 10)}"
    namespace = "kube-system"
  }

  spec {
    backoff_limit = 3
    # No ttl_seconds_after_finished: a Job the TTL controller deletes runs again
    # at the next apply (see above).

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"      = "cilium-bootstrap-reconciler"
          "app.kubernetes.io/component" = "bootstrap"
        }
      }
      spec {
        service_account_name = kubernetes_service_account_v1.bootstrap_reconciler.metadata[0].name
        restart_policy       = "OnFailure"

        container {
          name    = "kubectl"
          image   = "docker.io/alpine/k8s:1.37.3"
          command = ["sh", "-c"]
          args = [<<-EOT
            set -e
            echo "Waiting for cilium DaemonSet to converge..."
            kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
            echo "Restarting CoreDNS to pick up the Cilium datapath..."
            kubectl -n kube-system rollout restart deployment/coredns
            echo "Restarting EBS CSI workloads to pick up the Cilium datapath..."
            kubectl -n kube-system rollout restart daemonset/ebs-csi-node
            kubectl -n kube-system rollout restart deployment/ebs-csi-controller
            echo "Restarting the CSI snapshot controller to pick up the Cilium datapath..."
            kubectl -n kube-system rollout restart deployment/snapshot-controller
            echo "Waiting for CoreDNS, EBS CSI and snapshot controller workloads to be Ready..."
            kubectl -n kube-system rollout status deployment/coredns --timeout=300s
            kubectl -n kube-system rollout status daemonset/ebs-csi-node --timeout=300s
            kubectl -n kube-system rollout status deployment/ebs-csi-controller --timeout=300s
            kubectl -n kube-system rollout status deployment/snapshot-controller --timeout=300s
            echo "Done."
          EOT
          ]
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
    update = "10m"
  }

  depends_on = [
    helm_release.cilium,
    kubectl_manifest.disable_aws_node,
    kubernetes_cluster_role_binding_v1.bootstrap_reconciler,
  ]
}

################################################################################
# Bootstrap: ArgoCD
################################################################################

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  namespace        = "argocd"
  create_namespace = true

  values = [yamlencode({
    server = {
      replicas = var.argocd_server_replicas
    }
    controller = {
      replicas = 1
    }
    repoServer = {
      replicas = var.argocd_repo_replicas
    }
    applicationSet = {
      replicas = var.argocd_appset_replicas
    }

    # Teach ArgoCD how to read the health of OUR CRDs.
    #
    # Without this the agent-platform Application can NEVER report Healthy — so the
    # convergence gate (`kubectl wait --for=condition=Healthy applications --all`) can
    # never pass. It times out on every install, against a platform that is in fact
    # fully reconciled:
    #
    #   Platform/ops       phase=Ready   ModelAccessScoped=True  NamespaceReady=True
    #   ModelGateway/ops   phase=Ready   RoutesReconciled=True   (2 routes live)
    #   Tenant/protohypd   phase=Active  Aggregated=True
    #   BudgetPolicy/ops                 BudgetReconciled=True
    #
    #   argocd:  agent-platform  Progressing/Synced   <- forever
    #
    # ArgoCD ships health checks for the CRDs it knows and cannot guess at ours. This is
    # precisely what resource.customizations.health.* exists for; registering them is the
    # idiomatic answer, not a workaround.
    #
    # Keyed on status.phase, deliberately:
    #
    #   - observedGeneration is NOT usable here. Tenant and BudgetPolicy never publish
    #     it, and Platform's lags its own generation — so the usual "has the controller
    #     caught up" test reports a healthy platform as stalled.
    #
    #   - The conditions have MIXED POLARITY. `Suspended=False` and
    #     `TenantBudgetExceeded=False` are the GOOD states. The obvious check — "any
    #     condition is False, therefore unhealthy" — would mark every healthy Platform
    #     and every solvent Tenant as broken.
    #
    # A CR with no phase but a written status (BudgetPolicy) has been reconciled by its
    # controller, so it is Healthy. One with no status at all has not been seen yet, so
    # it is Progressing.
    configs = {
      # The API GROUP of each CRD, verified against the live cluster — they are NOT all
      # platform.nanohype.dev, which is the obvious and wrong assumption:
      #
      #   Platform, Tenant           platform.nanohype.dev
      #   ModelGateway               agents.nanohype.dev
      #   BudgetPolicy               governance.nanohype.dev
      #   AgentgatewayParameters     agentgateway.dev
      #
      # A customization keyed on the wrong group is silently ignored — ArgoCD does not
      # warn that a health check matches nothing, so the Application simply stays
      # Progressing and the key looks correct in the ConfigMap.
      cm = {
        "resource.customizations.health.platform.nanohype.dev_Platform"       = local.platform_cr_health
        "resource.customizations.health.platform.nanohype.dev_Tenant"         = local.platform_cr_health
        "resource.customizations.health.agents.nanohype.dev_ModelGateway"     = local.platform_cr_health
        "resource.customizations.health.governance.nanohype.dev_BudgetPolicy" = local.platform_cr_health
        # AgentgatewayParameters is deliberately ABSENT.
        #
        # It is a config-only CR: nothing reconciles it, so nothing ever writes a status
        # to it. Registering the health check above rated it Progressing ("awaiting
        # controller") forever — and one Progressing node is enough to hold the whole
        # agent-platform Application at Progressing, which is the exact failure the health
        # checks were added to fix.
        #
        # With no customization, ArgoCD returns nil health for it and treats it as
        # Healthy, which is correct: a config object with no controller has nothing to be
        # unhealthy about. The right check for a CR is "does a controller own this", not
        # "is it one of ours".
      }

      # repo-server refuses to generate manifests for a directory source whose
      # combined size exceeds this, defaulting to 10M. The Argo Workflows CRDs
      # are 11M at argo-workflows-1.0.23 — four of the eight files carry full
      # OpenAPI schemas at ~2.5M each — so the argo-workflows-crds Application
      # fails comparison outright:
      #
      #   ComparisonError: failed to generate manifest for source 1 of 1:
      #   exceeded max combined manifest file size
      #
      # Nothing about that is visible upstream of a live sync. The Application
      # manifest is valid, the sync-wave gate confirms the CRDs precede their
      # consumers, and the failure only appears as a downstream symptom: the
      # WorkflowTemplate kind is never registered, so the operator chart's
      # eval-runner WorkflowTemplate fails admission and the operator never
      # installs at all.
      #
      # Raising the ceiling rather than switching the source to the chart's
      # `crds/minimal` directory. minimal is 852K because it replaces each spec
      # with x-kubernetes-preserve-unknown-fields — workflowtemplates drops from
      # 2.5M to 1.7k — which installs a CRD that validates nothing. A resource
      # whose schema accepts anything is a control in name only, and the trade
      # here is memory for real admission validation.
      #
      # 20M is headroom over the measured 11M, not a ceiling chosen for its own
      # sake: these CRDs grow with every Argo Workflows release, and the cost of
      # rediscovering this is a full cluster build. It applies to every directory
      # source, and upstream notes manifest generation can expand memory by up to
      # 300x, so it is deliberately the smallest value that clears the payload
      # with room to move rather than an arbitrarily large one.
      params = {
        "reposerver.max.combined.directory.manifests.size" = "20M"
      }
    }
  })]

  # ArgoCD must come up on the SETTLED cilium datapath, not race it.
  #
  # depends_on = [helm_release.cilium] is not enough: a helm_release completes when the
  # RELEASE is deployed, not when the cilium DaemonSet is Ready on every node. ArgoCD
  # and the reconciler Job below both depended only on the release, so they ran in
  # parallel — and ArgoCD's pods could be scheduled while VPC CNI was still the active
  # datapath. They then kept stale ENI-backed routes and could not reach the cluster
  # service VIPs at all:
  #
  #   app-of-apps  ComparisonError: failed to generate manifest:
  #     rpc error: code = Unavailable desc = connection error:
  #     dial tcp 172.20.62.128:8081 (argocd-repo-server): i/o timeout
  #   application-controller: dial tcp 172.20.55.0:6379 (redis): i/o timeout
  #
  # Every pod Running, every endpoint present, and ArgoCD unable to talk to itself. The
  # app-of-apps generated nothing, so a fresh install produced an empty cluster that
  # looked healthy. Restarting ArgoCD fixed it instantly, which is what proved the race.
  #
  # The Job already does the waiting we need — it blocks on `kubectl rollout status
  # daemonset/cilium` and then restarts the workloads that pre-date cilium. Ordering
  # ArgoCD after it means ArgoCD starts on a converged datapath and never needs the
  # remediation. Fix the ordering, don't add ArgoCD to the restart list.
  depends_on = [kubernetes_job_v1.restart_pre_cilium_addons]
}

################################################################################
# ArgoCD Cluster Secret (drives ApplicationSet generators)
################################################################################


resource "kubernetes_secret_v1" "argocd_cluster" {
  metadata {
    name      = "in-cluster"
    namespace = "argocd"
    labels = merge({
      "argocd.argoproj.io/secret-type" = "cluster"
      "environment"                    = var.environment
      "account_id"                     = local.account_id
      "region"                         = var.region
      "cluster_name"                   = var.cluster_name
      "vpc_id"                         = var.vpc_id
      # Always set, so an eks-gitops ApplicationSet generator can select on the
      # network mode unconditionally (a generator can't branch on an annotation's
      # presence). create for a self-owned VPC, adopt for a participated one.
      "network_mode" = var.network_mode
      # Always set, for the same reason network_mode is: an ApplicationSet
      # generator selects on a value, it cannot branch on a key's absence. A
      # conditional label here would make every full-tier generator silently
      # match nothing on a cluster that simply predates the label.
      "observability/tier" = var.observability_tier
      }, var.enable_agent_platform ? {
      # Opts this cluster into the eks-agent-platform operator ApplicationSet.
      # Disable to install the operator out of band (see enable_agent_platform).
      "eks-agent-platform/enabled" = "true"
      } : {}, var.enable_managed_monitoring ? {
      # Opts this cluster into the opencost ApplicationSet, which gates on this
      # dedicated label rather than eks-agent-platform/enabled. opencost queries
      # Amazon Managed Prometheus and needs the monitoring/amp-workspace-id
      # annotation to render, so it targets managed-monitoring clusters, not every
      # agent-platform cluster. Same condition that stamps the AMP annotations
      # opencost reads (the monitoring/* annotations below), so a cluster carrying
      # this label always carries those annotations too.
      "monitoring/managed" = "true"
      } : {}, local.wire_tenants_repo ? {
      # Opts this cluster into the portal-tenants ApplicationSet, which applies
      # the tenant boundary manifests the portal commits to the tenants repo.
      #
      # Same condition that registers ArgoCD's read-only deploy key for that
      # repo and stamps the gitops/tenants-repo-url annotation below, because
      # the three are one wiring: a key with no consumer installed reads
      # nothing, and the appset's generator resolves its repoURL from that
      # annotation under missingkey=error, so a label without it fails to
      # render rather than silently generating no tenants.
      "portal/tenants-enabled" = "true"
    } : {})
    # Per-cluster wiring for the agent-platform operator: the EKS cluster name
    # (the operator creates the tenant Pod Identity associations on it) + the
    # deterministic operator role ARN (path-scoped, named by agent-iam as
    # <cluster_name>-agent-platform-operator). The eks-gitops operator ApplicationSet
    # reads these via the ArgoCD cluster generator and injects them as Helm
    # values, so the operator gets its config without the account ID ever being
    # committed to the public gitops repos. Annotations (not labels) because ARNs
    # contain characters that label values disallow.
    annotations = merge({
      # The addon catalog this cluster syncs from. Published here so the
      # ApplicationSets can template their own source repoURL off the cluster
      # generator ({{ index .metadata.annotations "gitops/repo-url" }}) instead of
      # hardcoding an org into the manifests. Without this every appset in a forked
      # catalog still pulls from the upstream org's repo, which makes the fork inert.
      "gitops/repo-url"    = var.gitops_repo_url
      "gitops/repo-branch" = var.gitops_repo_branch

      "eks-agent-platform/operator-role-arn" = "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/eks-agent-platform/${var.cluster_name}-agent-platform-operator"
      }, local.wire_tenants_repo ? {
      # The tenants repo the portal commits tenant boundary manifests to. The
      # portal-tenants ApplicationSet resolves its generator repoURL from here
      # for the same reason every addon appset resolves its source from
      # gitops/repo-url: an org named in the manifest makes a fork inert, and a
      # deploy key registered for one URL against an appset pointing at another
      # is a credential wired to the wrong repo.
      #
      # An annotation, not a label: an org/name slug and an SSH remote both
      # carry characters a label value disallows.
      "gitops/tenants-repo-url" = var.tenants_repo_url
      } : {}, var.enable_eval_runtime ? {
      # eval-runner reports bucket, read from the eval-runtime SSM param. The
      # eval-runner role is bound by Pod Identity, so no role ARN is published.
      "eks-agent-platform/eval-reports-bucket" = data.aws_ssm_parameter.eval_reports_bucket[0].value
      } : {}, var.enable_managed_monitoring ? {
      # Amazon Managed Grafana workspace URL, read from the managed-monitoring SSM
      # param. The dashboards ApplicationSet injects it into the Grafana CR.
      "monitoring/grafana-url" = data.aws_ssm_parameter.grafana_url[0].value
      # AMP query endpoint + workspace id. The opencost ApplicationSet reads the
      # workspace id to point opencost at Managed Prometheus through a sigv4 proxy.
      "monitoring/amp-endpoint"     = data.aws_ssm_parameter.amp_endpoint[0].value
      "monitoring/amp-workspace-id" = data.aws_ssm_parameter.amp_workspace_id[0].value
      # Loki + Tempo S3 buckets, read from the SSM parameters cluster-addons publishes. The
      # addons-observability ApplicationSet injects them as the object-storage backend for logs
      # and traces, so a cluster's telemetry survives the cluster (Loki and Tempo default to
      # in-cluster PVCs, which die with the node). Credentials resolve from the collectors' Pod
      # Identity associations — no static-key Secret.
      "observability/loki-bucket"  = data.aws_ssm_parameter.loki_bucket[0].value
      "observability/tempo-bucket" = data.aws_ssm_parameter.tempo_bucket[0].value
      } : {}, var.enable_velero_backup ? {
      # Velero backup bucket, read from the SSM parameter the cluster-addons
      # component publishes. The addons-velero ApplicationSet injects it as the
      # backup + snapshot storage location. Absent where Velero isn't run
      # (development/hub) — the addons-velero generator excludes those clusters.
      "velero/backup-bucket" = data.aws_ssm_parameter.velero_bucket[0].value
      } : {}, var.enable_argo_workflows ? {
      # Argo Workflows artifact bucket, read from the SSM parameter the cluster-addons
      # component publishes. The argo-workflows ApplicationSet injects it as the S3
      # artifact repository (credentials resolve from the ambient chain via Argo's
      # Pod Identity association — no static-key Secret). Absent where Argo Workflows
      # isn't run — the argo-workflows generator excludes those clusters.
      "argo-workflows/artifact-bucket" = data.aws_ssm_parameter.argo_workflows_bucket[0].value
      } : {}, var.enable_external_dns ? {
      # This environment's primary domain, read from the SSM parameter the dns
      # component publishes. The addons-external-dns ApplicationSet uses it as
      # external-dns's domainFilter, confining the controller to this cluster's
      # Route53 zone. Absent on the hub, which runs no external-dns.
      "external-dns/domain-filter" = data.aws_ssm_parameter.external_dns_domain_filter[0].value
      } : {}, var.network_mode == "adopt" ? {
      # Private subnet IDs for Karpenter node placement on an adopt cluster. The
      # addons-operations-kustomize ApplicationSet reads this annotation to seed
      # NodePool subnet selectors — an ApplicationSet generator can only see the
      # cluster-registry Secret. Kyverno LB subnet injection does NOT read this
      # (or any Secret annotation); it reads kube-system/network-config below.
      # Public subnets are ConfigMap-only for the same reason: nothing on the
      # Secret reads them. Absent in create mode (tag auto-discovery works
      # there). Annotation, not label, because a comma-joined subnet-ID list
      # exceeds label-value char rules.
      "network/private-subnet-ids" = join(",", var.private_subnet_ids)
    } : {})
  }

  data = {
    name   = "in-cluster"
    server = "https://kubernetes.default.svc"
  }

  depends_on = [helm_release.argocd]
}

################################################################################
# Network config ConfigMap (read by Kyverno LB subnet injection)
#
# A cluster-local, always-present record of how this cluster's VPC was
# provisioned and which subnets it uses. The eks-gitops scheme-aware Kyverno
# MutatingPolicy inject-adopt-lb-subnets reads this with a CEL resource lookup at
# admission time — an ApplicationSet generator can only see the cluster-registry
# Secret, but Kyverno needs an in-cluster resource. An absent (NotFound) ConfigMap
# is not an error: the lookup resolves every field to empty and the policy
# injects nothing, so on an adopt cluster a missing record silently leaves load
# balancers without subnets (they then fail to provision). A lookup that fails
# another way (e.g. RBAC-denied) does error, and failurePolicy Ignore admits the
# object unmutated. Written in BOTH modes so the record
# states the mode rather than leaving it to be inferred from absence: a create
# cluster carries empty subnet CSVs (its load balancer controllers auto-discover
# subnets by the ELB role tags the cluster stamps), an adopt cluster carries the
# explicit private/public subnet IDs a participant can't discover by tag, and the
# mutation is scheme-aware — internal load balancers land on the private subnets,
# internet-facing ones on the public subnets.
################################################################################

resource "kubernetes_config_map_v1" "network_config" {
  metadata {
    name      = "network-config"
    namespace = "kube-system"
  }

  data = {
    network_mode       = var.network_mode
    private_subnet_ids = var.network_mode == "adopt" ? join(",", var.private_subnet_ids) : ""
    public_subnet_ids  = var.network_mode == "adopt" ? join(",", var.public_subnet_ids) : ""
  }

  depends_on = [helm_release.cilium]
}

################################################################################
# ArgoCD Platform AppProject
################################################################################

resource "kubectl_manifest" "platform_project" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "AppProject"
    metadata = {
      name      = "platform"
      namespace = "argocd"
    }
    spec = {
      description = "Platform infrastructure addons"
      sourceRepos = ["*"]
      destinations = [{
        server    = "https://kubernetes.default.svc"
        namespace = "*"
      }]
      clusterResourceWhitelist = [{
        group = "*"
        kind  = "*"
      }]
    }
  })

  depends_on = [helm_release.argocd]
}

################################################################################
# App-of-Apps Bootstrap Application
################################################################################

resource "kubectl_manifest" "app_of_apps" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name      = "app-of-apps"
      namespace = "argocd"
    }
    spec = {
      project = "default"
      source = {
        repoURL        = var.gitops_repo_url
        targetRevision = var.gitops_repo_branch
        path           = "applicationsets"
      }
      destination = {
        server    = "https://kubernetes.default.svc"
        namespace = "argocd"
      }
      syncPolicy = {
        automated = {
          prune    = true
          selfHeal = true
        }
      }
    }
  })

  depends_on = [kubernetes_secret_v1.argocd_cluster]
}
