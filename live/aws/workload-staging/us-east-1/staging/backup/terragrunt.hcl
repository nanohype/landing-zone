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
  alert_email_parameter = "/eks-agent-platform/staging/alerts/email"

  enable_vault_lock = false

  backup_plans = {
    daily = {
      schedule       = "cron(0 3 * * ? *)"
      retention_days = 14
    }
    weekly = {
      schedule       = "cron(0 4 ? * SUN *)"
      retention_days = 30
    }
  }
}
