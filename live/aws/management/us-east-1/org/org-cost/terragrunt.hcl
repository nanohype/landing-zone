include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/org-cost.hcl"
  merge_strategy = "deep"
}

inputs = {
  org_budget_limit        = 10000
  budget_alert_thresholds = [50, 80, 100, 120]
  budget_alert_emails     = []

  # The management account's alert email, held in its SSM parameter store rather
  # than here (docs/operations.md, Alert recipients). Every org budget threshold
  # and the org anomaly subscription reach it, and the plan fails while it is
  # missing.
  alert_email_parameter = "/eks-agent-platform/org/alerts/email"

  enable_anomaly_detection = true
  anomaly_threshold        = 100

  enable_compute_optimizer = true

  # Cost allocation tags to activate. Empty until a key has billed: AWS lists a key
  # only after a resource carrying it has run, and an apply naming one it does not
  # list fails. Environment goes here first, because every cost budget filters on
  # it and sees $0 until it is active. PlatformId follows, then
  # karpenter.sh/nodepool, each once `aws ce list-cost-allocation-tags` shows it
  # (components/aws/org-cost/README.md, Cost allocation tags).
  cost_allocation_tag_keys = []

  # The account's one Cost and Usage Report. A CUR has no filter — it always covers the
  # whole account — so this belongs to the single org-scoped root rather than to any
  # per-environment one, and there is exactly one of it.
  #
  # It is the billed side of every budget the platform enforces. Consumers read its
  # location from /platform/org/cost/cur-export-{bucket,prefix,name} and build their own
  # query layer over it; nothing else in the org defines a CUR.
  enable_cur_export = true

  cost_categories = {
    ByEnvironment = {
      rule_version = "CostCategoryExpression.v1"
      rules = [
        {
          value = "Production"
          rule = {
            tags = { key = "Environment", values = ["production"] }
          }
        },
        {
          value = "Staging"
          rule = {
            tags = { key = "Environment", values = ["staging"] }
          }
        },
        {
          value = "Development"
          rule = {
            tags = { key = "Environment", values = ["development"] }
          }
        },
      ]
      default_value = "Untagged"
    }
  }
}
