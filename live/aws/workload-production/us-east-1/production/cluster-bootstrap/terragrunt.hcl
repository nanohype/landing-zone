include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/cluster-bootstrap.hcl"
  merge_strategy = "deep"
}

# Velero (staging/production only), Argo Workflows (production only), and
# external-dns (every non-hub environment) all run on this cluster, so
# cluster-bootstrap stamps their bucket/domain annotations from the SSM parameters
# cluster-addons and dns publish. The environment's managed-monitoring workspaces
# and the Loki and Tempo buckets cluster-addons creates are stamped the same way.
# Order all three before this leaf so those parameters exist by the time it
# applies.
dependencies {
  paths = ["../cluster-addons", "../dns", "../managed-monitoring"]
}

inputs = {
  cilium_operator_replicas = 2
  argocd_server_replicas   = 2
  argocd_repo_replicas     = 2
  argocd_appset_replicas   = 2

  # Pinned explicitly rather than inheriting the floor default: this cluster
  # already runs the full LGTM stack, and letting it fall to floor would delete
  # Loki, Tempo and the Grafana operator out from under live telemetry.
  observability_tier = "full"

  enable_velero_backup      = true
  enable_argo_workflows     = true
  enable_external_dns       = true
  enable_managed_monitoring = true
}
