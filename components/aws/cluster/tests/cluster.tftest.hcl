# Unit tests for the cluster component — the root of the platform's dependency
# chain (EKS + secrets-encryption KMS + addon IRSA + the per-cluster subnet-tag
# handoff). The wrapped community EKS / Karpenter / KMS modules are exercised
# upstream; what THIS component owns, and what a silent regression would quietly
# break, is its own composition logic:
#
#   1. env-first cluster name — local.cluster_name = "<environment>-<cluster_name>"
#      feeds every cluster-scoped IAM/KMS/S3 name and the ownership tag; inverting
#      or doubling it collides co-located clusters or breaks cross-repo contracts.
#   2. subnet-ownership tag handoff — in create mode the cluster stamps
#      kubernetes.io/cluster/<cluster>=shared on the shared subnets; in the
#      cross-account adopt topology (stamp_subnet_tags=false) it stamps NONE, because
#      a participant cannot tag a foreign-owned subnet (the owner does it instead).
#   3. permissions-boundary conversion — the unset "" default becomes null (no
#      boundary), and a real ARN flows through unchanged, so IAM never gets a literal
#      empty-string boundary.
#   4. secure-by-default guards — public API endpoint requires a non-empty CIDR
#      allow-list; the cluster name's length bounds, cluster_version shape, and
#      system node disk floor are all enforced at variable validation.
#
# PROVIDER STRATEGY: mock the aws/time/tls providers with valid computed defaults
# (ARNs, AZ lists, the EKS cluster's OIDC issuer + CA) so the wrapped modules plan
# offline with no credentials or network. The assertions read the component's own
# locals + root resources, so they test this component's logic directly.

mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com", reverse_dns_prefix = "com.amazonaws" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:iam::123456789012:user/test", user_id = "AIDTEST" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-1", id = "us-east-1" }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:role/creator" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"], zone_ids = ["use1-az1", "use1-az2", "use1-az3"] }
  }
  mock_resource "aws_iam_role" { defaults = { arn = "arn:aws:iam::123456789012:role/mock" } }
  mock_resource "aws_iam_policy" { defaults = { arn = "arn:aws:iam::123456789012:policy/mock" } }
  mock_resource "aws_kms_key" { defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/mock" } }
  mock_resource "aws_sqs_queue" { defaults = { arn = "arn:aws:sqs:us-east-1:123456789012:mock", url = "https://sqs.us-east-1.amazonaws.com/123456789012/mock" } }
  mock_resource "aws_cloudwatch_log_group" { defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:mock" } }
  mock_resource "aws_security_group" { defaults = { id = "sg-mock", arn = "arn:aws:ec2:us-east-1:123456789012:security-group/sg-mock" } }
  mock_resource "aws_launch_template" { defaults = { id = "lt-mock0000000000000", latest_version = 1 } }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:us-east-1:123456789012:cluster/mock"
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-1.amazonaws.com/id/MOCK" }] }]
      certificate_authority = [{ data = "bW9jay1jYQ==" }]
    }
  }
}
mock_provider "time" {
  mock_resource "time_static" { defaults = { rfc3339 = "2026-01-01T00:00:00Z" } }
}
mock_provider "tls" {
  mock_data "tls_certificate" {
    defaults = { certificates = [{ sha1_fingerprint = "9e99a48a9960b14926bb7f3b02e22da2b0ab7280" }] }
  }
}

variables {
  region             = "us-east-1"
  environment        = "development"
  team               = "platform"
  vpc_id             = "vpc-0mock"
  private_subnet_ids = ["subnet-a", "subnet-b", "subnet-c"]
  public_subnet_ids  = ["subnet-x", "subnet-y", "subnet-z"]
}

# ── Invariant 1: env-first cluster name + tags ──
run "cluster_name_is_env_first" {
  command = plan

  assert {
    condition     = local.cluster_name == "development-platform"
    error_message = "local.cluster_name must be <environment>-<cluster_name> (env-first), e.g. development-platform"
  }
  assert {
    condition     = local.tags["Component"] == "cluster" && local.tags["Team"] == "platform"
    error_message = "local.tags must carry Component=cluster and Team=<var.team>"
  }
  # The mocked EKS cluster's OIDC issuer is stripped of its scheme for the IAM
  # condition-key form every IRSA trust uses.
  assert {
    condition     = local.oidc_issuer == "oidc.eks.us-east-1.amazonaws.com/id/MOCK"
    error_message = "local.oidc_issuer must be the issuer URL with https:// stripped"
  }
}

# ── Invariant 2: create-mode subnet-ownership tags stamped on every subnet ──
#
# The resource is count-indexed, NOT for_each-keyed: in the create-mode vend the
# subnet IDs are module.network outputs unknown until apply, and for_each would
# fail such a from-scratch plan (its keys must be known at plan) while count needs
# only the list LENGTH (known — it derives from max_azs). Asserting index [0]
# addressing here locks that in: a revert to for_each keys the instances by subnet
# ID string, and [0] would no longer resolve.
run "subnet_ownership_tags_stamped_in_create_mode" {
  command = plan

  assert {
    condition     = length(aws_ec2_tag.subnet_cluster_ownership) == 6
    error_message = "stamp_subnet_tags = true (default) must stamp one ownership tag per subnet (3 private + 3 public = 6)"
  }
  assert {
    condition     = aws_ec2_tag.subnet_cluster_ownership[0].key == "kubernetes.io/cluster/development-platform"
    error_message = "the ownership tag key must be kubernetes.io/cluster/<cluster> (cluster in the KEY, so siblings coexist)"
  }
  assert {
    condition     = aws_ec2_tag.subnet_cluster_ownership[0].value == "shared"
    error_message = "the ownership tag value must be 'shared'"
  }
  # The private set is tagged first, then the public set (concat order); index 3 is
  # the first public subnet. Guards the resource_id wiring against a count.index
  # off-by-one that a keyless count could otherwise hide.
  assert {
    condition     = aws_ec2_tag.subnet_cluster_ownership[0].resource_id == "subnet-a" && aws_ec2_tag.subnet_cluster_ownership[3].resource_id == "subnet-x"
    error_message = "ownership tags must cover the private subnets then the public subnets, in concat order"
  }
}

# ── Invariant 2 (other half): adopt topology stamps NO subnet tags ──
run "subnet_tags_gated_off_in_adopt_topology" {
  command = plan

  variables {
    stamp_subnet_tags = false
  }

  assert {
    condition     = length(aws_ec2_tag.subnet_cluster_ownership) == 0
    error_message = "stamp_subnet_tags = false must stamp NO ownership tags — a participant cannot tag a foreign-owned subnet"
  }
}

# ── Invariant 3: permissions-boundary conversion ──
run "permissions_boundary_empty_becomes_null" {
  command = plan

  assert {
    condition     = local.cluster_permissions_boundary == null
    error_message = "the unset (empty-string) boundary must convert to null, so IAM roles attach no boundary"
  }
}

run "permissions_boundary_arn_flows_through" {
  command = plan

  variables {
    cluster_permissions_boundary_arn = "arn:aws:iam::123456789012:policy/eks-fleet/vend-boundary"
  }

  assert {
    condition     = local.cluster_permissions_boundary == "arn:aws:iam::123456789012:policy/eks-fleet/vend-boundary"
    error_message = "a real boundary ARN must flow through local.cluster_permissions_boundary unchanged"
  }
}

# ── Invariant 4: a public API endpoint with no allow-list is rejected ──
run "public_endpoint_requires_allowlist" {
  command = plan

  variables {
    cluster_endpoint_public_access = true
    # deliberately no cidrs — must be rejected, never defaulted to 0.0.0.0/0
  }

  expect_failures = [
    var.cluster_endpoint_public_access_cidrs,
  ]
}

# ── Invariant 4: the cluster IAM role prefix fits IAM's 38 ──
#
# <environment>-<cluster_name>-cluster- is a name_prefix, so a 15-character
# environment leaves the base 13. For every real region the bucket bound refuses
# a long name first, so these two runs set a one-character region, which no AWS
# region is, to make the prefix's own rule the one that decides.
run "cluster_name_at_the_role_prefix_budget_is_accepted" {
  command = plan

  variables {
    region       = "x"
    environment  = "aaaaaaaaaaaaaaa"
    cluster_name = "toolongcluste" # 13 chars -> -cluster- prefix = 38
  }

  assert {
    condition     = local.cluster_name == "aaaaaaaaaaaaaaa-toolongcluste"
    error_message = "a 13-character base beside a 15-character environment fills the cluster role prefix's 38 exactly and must be accepted"
  }
}

run "cluster_name_length_budget_enforced" {
  command = plan

  variables {
    region       = "x"
    environment  = "aaaaaaaaaaaaaaa"
    cluster_name = "toolongcluster" # 14 chars -> -cluster- prefix = 39 > 38
  }

  expect_failures = [
    var.cluster_name,
  ]
}

# ── Invariant 4: the base name may not repeat the environment token ──
#
# The resource-naming standard makes no-doubled-env a reject rule, and this is the
# composition site it exists for: local.cluster_name joins "<environment>-" onto
# this value with nothing downstream that can reject the result, so a doubled name
# applies cleanly and carries into every cluster-scoped IAM/KMS/S3 name derived
# from it. Both shapes are tested because they fail differently — an exact match
# doubles the token, a prefixed value buries it mid-name.
run "cluster_name_rejects_the_environment_token" {
  command = plan

  variables {
    cluster_name = "development"
  }

  expect_failures = [
    var.cluster_name,
  ]
}

#
# The prefixed case runs against a short environment on purpose: with
# environment = "development" every prefixed value is already over the 12-char
# budget, so the run would go red on the length rule and prove nothing about
# no-doubled-env. "hub" is a real environment in this tree and leaves room.
run "cluster_name_rejects_an_environment_prefixed_base" {
  command = plan

  variables {
    environment  = "hub"
    cluster_name = "hub-platform"
  }

  expect_failures = [
    var.cluster_name,
  ]
}

# ── Invariant 4: cluster_version must be major.minor only ──
run "cluster_version_must_be_major_minor" {
  command = plan

  variables {
    cluster_version = "v1.36.2"
  }

  expect_failures = [
    var.cluster_version,
  ]
}

# ── Invariant 4: the system node disk floor guards against the DiskPressure bug ──
run "system_node_disk_floor_enforced" {
  command = plan

  variables {
    system_node_disk_size = 20
  }

  expect_failures = [
    var.system_node_disk_size,
  ]
}

# ── Invariant: extraVolumeTags cannot stop the driver from starting ──
#
# A PVC-created EBS volume is not in terraform state and carries only what the
# CSI driver stamps on it, so the teardown sweep — which filters on
# kubernetes.io/cluster/<name> — depends on the driver applying that tag. It
# does: --k8s-tag-cluster-id, passed by the EKS addon, exists for exactly that.
#
# The risk this component controls is the opposite one. Anything it adds to
# extraVolumeTags is passed straight through to --extra-tags, where a reserved
# key is fatal at startup rather than ignored.
#
# The assertion reads the LOCAL, not module.eks.cluster_addons — that output is
# unknown at plan time, so a condition reading it passes whether or not the input
# is set. The first draft of this test did exactly that and survived deleting the
# whole configuration_values block.
#
# What this pair cannot see on its own is the addon ceasing to consume the local.
# tflint closes that: terraform_unused_declarations reports
# `local.ebs_csi_volume_tags is declared but not used`, verified by disconnecting
# it. The value is asserted here; that it is wired is asserted by lint.
# This assertion was inverted, and it kept the cluster from ever building.
#
# It required extraVolumeTags to CARRY kubernetes.io/cluster/<name>. The driver
# reserves that prefix for tags it manages itself and exits on startup if one is
# passed in --extra-tags — `invalid extra tags: tag key prefix 'kubernetes.io' is
# reserved`. So the test enforced a value that makes ebs-plugin CrashLoopBackOff,
# leaves the addon in CREATING with an empty health array through terraform's 20m
# wait, and fails the apply. It also failed anyone who tried to remove the tag,
# which is how a wrong invariant outlives its own discovery.
#
# Nothing it examined could have caught that. A terraform local cannot say whether
# the driver accepts the value, and every fact that decides it — the reserved
# prefix, the startup exit, the flags the EKS addon already passes — lives outside
# this plan. Asserting harder on the local was never going to help.
#
# The sweep's filter was right the whole time. --k8s-tag-cluster-id is passed to
# the same container by the EKS addon and exists to stamp
# kubernetes.io/cluster/<id> = owned on each provisioned volume, so the tag
# arrives without this map. That guarantee is genuinely outside terraform's view;
# it is stated here rather than asserted, because a check that cannot see its
# subject is what this block used to be.
#
# What IS checkable here is the failure mode: no reserved-prefix key may appear.
run "ebs_csi_extra_tags_carry_no_reserved_prefix" {
  command = plan

  assert {
    condition     = length([for k in keys(local.ebs_csi_volume_tags) : k if startswith(k, "kubernetes.io/")]) == 0
    error_message = "extraVolumeTags carries a kubernetes.io/* key. The EBS CSI driver reserves that prefix and refuses to start, so ebs-plugin CrashLoopBackOffs and the addon never leaves CREATING. The cluster tag the orphan sweep filters on is applied by --k8s-tag-cluster-id, not by this map."
  }

  assert {
    condition     = length(keys(local.ebs_csi_volume_tags)) > 0
    error_message = "extraVolumeTags resolved empty — the addon would be wired to nothing, and an assertion over an empty map passes for the wrong reason"
  }
}

# The CloudWatch addon must not ship with Application Signals on.
#
# It defaults to ON, and on this cluster it is what breaks the addon. Its
# auto-monitor asks the API server for the `opentelemetry.io` group so it can
# annotate OpenTelemetryCollector CRs for auto-instrumentation. Nothing installs
# the OpenTelemetry Operator here, so the group never exists, the manager blocks
# ~30s on the discovery before binding its health server, and the liveness probe
# (initialDelay 15s, period 20s) kills it first — forever.
#
# The failure is quiet in the worst way: the agents keep publishing, every alarm
# stays fed, and only CR reconciliation dies. The addon sits DEGRADED while
# nothing a human looks at appears wrong, which is how installs ended up being
# run with --skip-preflight.
#
# Asserted here rather than trusted to a comment because the setting is an
# absence-by-default: leave it out of the map and the broken behaviour returns
# with nothing in the diff to notice.
run "cloudwatch_addon_disables_automonitor" {
  command = plan

  assert {
    condition     = local.cloudwatch_observability_config.manager.applicationSignals.autoMonitor.monitorAllServices == false
    error_message = "Application Signals auto-monitor is enabled on the CloudWatch addon. It blocks ~30s discovering the opentelemetry.io API group, which no component installs on this cluster, and the controller-manager is killed by its liveness probe before it ever binds :8081 — the addon reports DEGRADED indefinitely while the agents keep publishing. Auto-monitor exists to inject instrumentation into workloads that carry none; this platform instruments deliberately through its own OTel collector, so it has nothing to discover. Enabling it needs the OpenTelemetry Operator installed first, not just this flag."
  }

  # The metrics path the alarms depend on must survive the fix. Turning the
  # addon down is only correct while it is still the ContainerInsights producer.
  assert {
    condition     = local.cloudwatch_observability_config.agent.config.logs.metrics_collected.kubernetes.enhanced_container_insights == true
    error_message = "enhanced_container_insights is off. The observability component's alarms read ClusterName-only rollups that only the enhanced set publishes, so they would sit INSUFFICIENT_DATA with no producer."
  }
}

# ── Invariant: every managed add-on runs at a pinned version ──
#
# An add-on the version map names nothing for installs at most_recent, which rolls
# to each newer build on later applies while reading, in a plan, like a choice.
# That fallback is for a leaf's own map, which replaces the default whole. The
# default itself must pin every add-on the cluster installs, or a new add-on floats
# from its first apply with nothing in the diff to show it. A pin for an add-on the
# cluster does not install is the opposite defect: a version no apply reads, kept
# current by nobody.
#
# The assertions read local.eks_addons, the map module.eks is given, so they see
# the version each add-on installs at, not only what the variable's default holds.
run "every_managed_addon_is_pinned_by_default" {
  command = plan

  assert {
    condition     = alltrue([for name, addon in local.eks_addons : addon.addon_version != null && !addon.most_recent])
    error_message = "An EKS managed add-on has no pin in eks_addon_versions' default, so it installs at most_recent and rolls to each newer build on later applies. Pin it to the EKS-default version for the default cluster_version; the command is in the variable's description."
  }

  assert {
    condition     = length(setsubtract(keys(var.eks_addon_versions), keys(local.eks_addons))) == 0
    error_message = "eks_addon_versions' default pins an add-on the cluster does not install, a version no apply reads. Remove the pin, or install the add-on in eks.tf."
  }
}

# The EBS CSI driver can take a snapshot, but nothing in the cluster can ask it for
# one without the snapshot CRDs and controller, which EKS ships as a separate
# add-on. eks-gitops' Velero, under EnableCSI, snapshots a volume the driver
# provisioned through them. Dropping the controller while keeping the driver leaves
# no PVC snapshottable through CSI, and the driver reporting healthy throughout.
run "the_ebs_csi_driver_comes_with_the_snapshot_controller" {
  command = plan

  assert {
    condition     = contains(keys(local.eks_addons), "aws-ebs-csi-driver") && contains(keys(local.eks_addons), "snapshot-controller")
    error_message = "The cluster installs the EBS CSI driver without the snapshot-controller add-on, so nothing can ask the driver for a snapshot: no VolumeSnapshot CRDs, no controller, and Velero's CSI snapshots of its volumes fail."
  }
}

# A leaf's own map replaces the default whole, and an add-on it leaves out installs
# at most_recent: that add-on alone, while the ones the map names keep their pins.
run "a_leaf_map_floats_only_the_addons_it_leaves_out" {
  command = plan

  variables {
    eks_addon_versions = { kube-proxy = "v1.36.0-eksbuild.13" }
  }

  assert {
    condition     = local.eks_addons["kube-proxy"].addon_version == "v1.36.0-eksbuild.13" && !local.eks_addons["kube-proxy"].most_recent
    error_message = "kube-proxy, which the leaf's map pins, does not install at that pin."
  }

  assert {
    condition     = local.eks_addons["snapshot-controller"].addon_version == null && local.eks_addons["snapshot-controller"].most_recent
    error_message = "snapshot-controller, which the leaf's map leaves out, does not fall back to most_recent."
  }
}

# The EKS module names the system node group's IAM role with the prefix
# <env>-system-eks-node-group-, and IAM caps a name_prefix at 38, so an
# environment of 16 characters is refused where it enters, rather than at apply.
run "environment_too_long_for_the_node_group_role_prefix_is_refused" {
  command = plan

  variables {
    environment = "aaaaaaaaaaaaaaaa" # 16 chars -> -system-eks-node-group- = 39 > 38
    # One character, so the cluster name's own rules pass and only the
    # environment's refuses this run.
    cluster_name = "p"
  }

  expect_failures = [
    var.environment,
  ]
}

# The cluster's name is held to the tightest name built from it elsewhere,
# agent-iam's <cluster>-<account:12>-<region>-model-artifacts bucket at S3's 63.
# development plus a 12-character base in us-east-1 is exactly that budget, so
# it passes; one more character refuses it at this root's plan, before the
# cluster exists, rather than at agent-iam's plan after.
run "cluster_name_at_its_consumers_budget_is_accepted" {
  command = plan

  variables {
    cluster_name = "platformtwo1"
  }

  assert {
    condition     = local.cluster_name == "development-platformtwo1"
    error_message = "a 12-character base beside development in us-east-1 fits agent-iam's bucket exactly and must be accepted"
  }
}

run "cluster_name_too_long_for_its_consumers_is_refused" {
  command = plan

  variables {
    cluster_name = "platformtwo12"
  }

  expect_failures = [
    var.cluster_name,
  ]
}
