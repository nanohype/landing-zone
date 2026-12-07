include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/backup.hcl"
  merge_strategy = "deep"
}

inputs = {
  # The account's alert recipients, held in its SSM parameter store rather than
  # here (docs/operations.md, Alert recipients). Failed backup, copy and
  # restore-test jobs email it.
  # The plan fails while a named parameter is missing.
  alert_email_parameter = "/eks-agent-platform/development/alerts/email"

  enable_vault_lock = false

  # Restore testing stays off here: development's recovery points are disposable,
  # and each test run provisions real resources. Staging and production run it.

  backup_plans = {
    daily = {
      schedule       = "cron(0 3 * * ? *)"
      retention_days = 7
    }
  }
}
