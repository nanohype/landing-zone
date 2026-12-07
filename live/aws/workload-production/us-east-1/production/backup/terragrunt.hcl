include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/backup.hcl"
  merge_strategy = "deep"
}

inputs = {
  enable_vault_lock = true

  backup_plans = {
    daily = {
      schedule       = "cron(0 3 * * ? *)"
      retention_days = 35
    }
    weekly = {
      schedule       = "cron(0 4 ? * SUN *)"
      retention_days = 90
    }
    monthly = {
      schedule       = "cron(0 5 1 * ? *)"
      retention_days = 365
    }
  }

  # Restore testing, weekly (Sundays 05:00 UTC, the component's default): AWS Backup
  # restores the latest recovery point of each type the vault holds, validates it
  # for an hour and deletes it, with no human initiating it. Aurora, DynamoDB and
  # S3 are the kinds the platform's stores carry the BackupPolicy tag on. Each run
  # provisions real resources for that hour.
  restore_testing = {
    enabled        = true
    resource_types = ["Aurora", "DynamoDB", "S3"]
  }
}
