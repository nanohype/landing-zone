# Unit tests for backup's notification-topic encryption. AWS Backup publishes vault
# events (failed/expired jobs) to the backup-notifications SNS topic; the contract
# under test is that topic is SSE-KMS with a DEDICATED customer-managed key — kept
# separate from the recovery-point vault CMK so the topic grant never widens the
# vault key — and that the dedicated notifications key's policy admits exactly the
# backup service principal, scoped to this account. Drop the encryption or swap in
# alias/aws/sns and the vault event is either sent in the clear or silently dropped.
#
# Runs at command = plan against a mocked AWS provider. The topic's kms_master_key_id
# is wired to the notifications key ARN and the key policy is jsonencode()'d, so both
# render for real at plan time.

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
  # The mock's random default isn't a parseable ARN; pin the topic so the vault
  # notifications (topic ARN) plan cleanly. The two keys get distinct ARNs below.
  mock_resource "aws_sns_topic" {
    defaults = {
      arn = "arn:aws:sns:us-east-1:123456789012:mock"
    }
  }
  # The backup plan/selection references the backup service IAM role ARN.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::123456789012:role/mock"
    }
  }
  # The restore testing plan's include_vaults is ARN-validated at plan; pin the vault ARN so
  # the random mock default doesn't fail the parse.
  mock_resource "aws_backup_vault" {
    defaults = {
      arn = "arn:aws:backup:us-east-1:123456789012:backup-vault:mock"
    }
  }
}

# The vault key and the notifications key each get their own ARN. With one shared
# mock default, "the topic uses the notifications key" cannot tell that key from
# the vault's, and passes with the vault key wired in. Distinct ARNs make each
# key-wiring assertion name exactly one key.
override_resource {
  target = aws_kms_key.backup
  values = {
    arn    = "arn:aws:kms:us-east-1:123456789012:key/vault"
    key_id = "vault"
  }
}

override_resource {
  target = aws_kms_key.notifications
  values = {
    arn    = "arn:aws:kms:us-east-1:123456789012:key/notifications"
    key_id = "notifications"
  }
}

variables {
  environment = "development"
  region      = "us-east-1"
  team        = "platform"
}

# The backup-notifications topic is SSE-KMS with its dedicated notifications CMK —
# not unencrypted, not alias/aws/sns, and not the vault recovery-point key.
run "backup_notifications_topic_is_sse_kms_with_dedicated_cmk" {
  command = plan

  assert {
    condition     = aws_sns_topic.backup_notifications.kms_master_key_id == "arn:aws:kms:us-east-1:123456789012:key/notifications"
    error_message = "backup-notifications topic must be SSE-KMS referencing its dedicated notifications CMK ARN (never unencrypted, alias/aws/sns, or the vault key)"
  }

  # The other half of "kept separate": the vault encrypts recovery points with
  # the vault key, not the notifications key.
  assert {
    condition     = aws_backup_vault.this.kms_key_arn == "arn:aws:kms:us-east-1:123456789012:key/vault"
    error_message = "the backup vault must encrypt recovery points with its own vault CMK, not the notifications key"
  }
}

# The dedicated notifications CMK's policy admits the AWS Backup publisher,
# SourceAccount-scoped.
run "backup_notifications_key_admits_backup_publisher" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_kms_key.notifications.policy).Statement :
      s if try(s.Principal.Service, "") == "backup.amazonaws.com"
      && contains(try(tolist(s.Action), [s.Action]), "kms:GenerateDataKey*")
      && try(s.Condition.StringEquals["aws:SourceAccount"], "") == "123456789012"
    ]) == 1
    error_message = "backup-notifications CMK policy must admit backup.amazonaws.com for kms:GenerateDataKey*, scoped by aws:SourceAccount"
  }
}

# The key admitting the publisher is half of it: AWS Backup publishes only where
# the topic's own policy admits it, for this account and from this vault.
run "backup_notifications_topic_admits_this_vault_alone" {
  command = plan

  assert {
    condition = length([
      for s in jsondecode(aws_sns_topic_policy.backup_notifications.policy).Statement :
      s if try(s.Principal.Service, "") == "backup.amazonaws.com"
      && try(s.Action, "") == "SNS:Publish"
      && try(s.Condition.StringEquals["aws:SourceAccount"], "") == "123456789012"
      && try(s.Condition.ArnEquals["aws:SourceArn"], "") == aws_backup_vault.this.arn
    ]) == 1
    error_message = "the backup topic's policy must admit backup.amazonaws.com to publish, for this account and from this vault"
  }

  assert {
    condition     = toset(aws_backup_vault_notifications.this.backup_vault_events) == toset(["BACKUP_JOB_FAILED", "BACKUP_JOB_EXPIRED", "COPY_JOB_FAILED", "RESTORE_JOB_FAILED"])
    error_message = "the vault must report backup jobs that fail or run out of their window, failed copies and failed restores"
  }
}

# The local vault lock is GOVERNANCE mode, never COMPLIANCE. Governance omits
# changeable_for_days, keeping the lock removable by an explicit override; COMPLIANCE mode
# (set by changeable_for_days) is immutable after its grace period — the irreversible door
# the estate already got burned by. This is the acceptance criterion "no vault in COMPLIANCE
# mode without a named regulation."
run "vault_lock_is_governance_not_compliance" {
  command = plan

  variables {
    enable_vault_lock = true
  }

  assert {
    condition     = aws_backup_vault_lock_configuration.this[0].changeable_for_days == null
    error_message = "the local vault lock must be GOVERNANCE mode (changeable_for_days unset), never COMPLIANCE"
  }
}

# When a central vault is wired, every plan rule copies its recovery points to it — the
# resilience win that moves the durable copy out of the account holding the data.
#
# The destination account here is a plausible id, deliberately NOT the
# 666666666666 placeholder this test used to pin. That placeholder means "the
# backup account has not been provisioned", and a test asserting a copy_action
# to it reads as proof the wiring works against an account that cannot exist —
# which is exactly the reading that let live leaves compose a destination from
# it. _envcommon now refuses to compose an ARN while the placeholder stands.
run "plan_rules_copy_to_central_vault" {
  command = plan

  variables {
    central_vault_arn = "arn:aws:backup:us-east-1:444455556666:backup-vault:development-central-backup-vault"
  }

  assert {
    condition = alltrue([
      for plan in aws_backup_plan.this : anytrue([
        for rule in plan.rule : anytrue([
          for ca in rule.copy_action :
          ca.destination_vault_arn == "arn:aws:backup:us-east-1:444455556666:backup-vault:development-central-backup-vault"
        ])
      ])
    ])
    error_message = "with central_vault_arn set, every backup plan rule must carry a copy_action to the central vault"
  }
}

# No central vault and no per-plan override: no copy action is emitted — the shape before
# central backup is stood up.
run "no_copy_action_without_central_vault" {
  command = plan

  assert {
    condition = alltrue([
      for plan in aws_backup_plan.this : alltrue([
        for rule in plan.rule : length(rule.copy_action) == 0
      ])
    ])
    error_message = "without a central vault or a per-plan override, no copy_action should be emitted"
  }
}

# Restore testing is off by default (it provisions real resources), and when enabled it
# creates a plan plus one selection per protected-resource type, each testing all recovery
# points of that type.
run "restore_testing_absent_by_default" {
  command = plan

  assert {
    condition     = length(aws_backup_restore_testing_plan.this) == 0
    error_message = "restore testing must be off by default"
  }
}

run "restore_testing_created_when_enabled" {
  command = plan

  variables {
    restore_testing = {
      enabled        = true
      resource_types = ["Aurora", "DynamoDB"]
    }
  }

  assert {
    condition     = length(aws_backup_restore_testing_plan.this) == 1
    error_message = "restore testing plan must be created when restore_testing.enabled is true"
  }

  assert {
    condition     = length(aws_backup_restore_testing_selection.this) == 2
    error_message = "one restore testing selection per resource type"
  }

  assert {
    condition = alltrue([
      for s in aws_backup_restore_testing_selection.this : contains(s.protected_resource_arns, "*")
    ])
    error_message = "each restore testing selection must test all protected resources of its type (protected_resource_arns = [\"*\"])"
  }
}

# The types staging and production test, and a selection each.
run "restore_testing_covers_each_type_the_vault_holds" {
  command = plan

  variables {
    restore_testing = {
      enabled        = true
      resource_types = ["Aurora", "DynamoDB", "S3"]
    }
  }

  assert {
    condition     = toset([for s in aws_backup_restore_testing_selection.this : s.protected_resource_type]) == toset(["Aurora", "DynamoDB", "S3"])
    error_message = "restore testing must select Aurora, DynamoDB and S3 recovery points, one selection each"
  }
}

# A type AWS Backup's restore testing does not accept is refused at plan.
run "restore_testing_refuses_an_unsupported_type" {
  command = plan

  variables {
    restore_testing = {
      enabled        = true
      resource_types = ["Aurora", "ElastiCache"]
    }
  }

  expect_failures = [var.restore_testing]
}

# The backup service role carries the caller's permissions boundary, and none by
# default. An unset input reaches IAM as no boundary, never as an empty string,
# and a value that is not a policy ARN is refused at plan rather than by IAM.
run "backup_role_carries_no_boundary_by_default" {
  command = plan

  assert {
    condition     = aws_iam_role.backup.permissions_boundary == null
    error_message = "with permissions_boundary_arn unset, the backup role must carry no boundary"
  }
}

run "backup_role_carries_the_boundary_it_is_given" {
  command = plan

  variables {
    permissions_boundary_arn = "arn:aws:iam::123456789012:policy/platform-boundary"
  }

  assert {
    condition     = aws_iam_role.backup.permissions_boundary == "arn:aws:iam::123456789012:policy/platform-boundary"
    error_message = "the backup role must carry the permissions boundary it is given"
  }
}

run "a_boundary_that_is_not_a_policy_arn_is_refused" {
  command = plan

  variables {
    permissions_boundary_arn = "platform-boundary"
  }

  expect_failures = [var.permissions_boundary_arn]
}

# The account's recipients reach this component's alert topic. How a subscription
# is made, and the checks on the parameters, are modules/aws/alert-recipients'
# tests.
run "the_alert_recipients_subscribe_the_backup_topic" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/production/alerts/email"
  }

  override_data {
    target = module.alert_recipients.data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call@example.com"
    }
  }

  assert {
    condition = (
      length(module.alert_recipients.emailed_topic_arns) == 1
      && module.alert_recipients.emailed_topic_arns["backup"] == aws_sns_topic.backup_notifications.arn
    )
    error_message = "the alert email must subscribe the backup topic"
  }
}

run "no_alert_parameter_subscribes_nothing" {
  command = plan

  assert {
    condition     = length(module.alert_recipients.emailed_topic_arns) == 0 && length(module.alert_recipients.paged_topic_arns) == 0
    error_message = "with no alert parameter named, nothing may be subscribed"
  }
}

run "alert_email_parameter_must_be_a_parameter_name" {
  command = plan

  variables {
    alert_email_parameter = "on-call@example.com"
  }

  expect_failures = [var.alert_email_parameter]
}
