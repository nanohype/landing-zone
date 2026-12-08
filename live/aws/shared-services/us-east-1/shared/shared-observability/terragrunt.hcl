include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/shared-observability.hcl"
  merge_strategy = "deep"
}

# The fleet-wide alarm topics, and the on-call address(es) they page.
#
# A workload cluster reaches these topics by opting in: its observability leaf sets
# `observability_mode = "adopt"` and passes this component's `sns_topic_arns` output
# as `adopt_topic_arns`. No leaf in this tree does, so every workload cluster runs
# the `create` default and builds its own private topics — these are created and
# have no publishers until an operator opts a cluster in.
#
# The ARNs cross an account boundary, so they are supplied as literal inputs on the
# consuming leaf rather than through a terragrunt `dependency`: a dependency on
# another account's state fails at config-parse time (see `docs/inputs.md`, and the
# gate at `scripts/check-account-local-deps.py`).
#
# An on-call address is an estate value, not a product default, so none is written
# here: `alert_email_endpoints` stays empty, and the fleet on-call's paging
# integration URL lives in this account's SSM parameter store instead
# (docs/operations.md, Alert recipients). The critical and warning topics subscribe
# it, and the plan fails while it is missing, because a topic with no subscription
# delivers nowhere and nothing in AWS reports that.
inputs = {
  alert_email_endpoints     = []
  paging_endpoint_parameter = "/eks-agent-platform/shared/alerts/pager_url"
}
