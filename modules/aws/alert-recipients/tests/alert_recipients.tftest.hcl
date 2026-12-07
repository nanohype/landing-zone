# Unit tests for the alert-recipients module: an account's paging URL and alert
# email, read from the SSM parameters the owner writes once and subscribed to the
# topics a component passes in.
#
# What has to hold:
#
#   1. A named parameter is read and must be a String: the read-only plan and
#      drift roles cannot decrypt a SecureString, so one would plan under the
#      deploy role and fail under drift.
#   2. The paging URL is https://, because SNS reaches a paging service over
#      HTTPS, and the email parameter holds one address. Either check fails the
#      plan rather than the subscription.
#   3. Each topic gets exactly the subscription its map names, keyed by the
#      caller's name, and the paging subscription waits for the endpoint's own
#      confirmation.
#   4. With no parameter named, nothing is read and nothing subscribed, so a leaf
#      that names none plans without the account holding one.

mock_provider "aws" {}

variables {
  paged_topic_arns = {
    critical = "arn:aws:sns:us-east-1:123456789012:development-platform-alerts-critical"
    warning  = "arn:aws:sns:us-east-1:123456789012:development-platform-alerts-warning"
  }
  emailed_topic_arns = {
    backup = "arn:aws:sns:us-east-1:123456789012:development-backup-notifications"
  }
}

run "no_parameter_named_reads_and_subscribes_nothing" {
  command = plan

  assert {
    condition = (
      length(data.aws_ssm_parameter.paging_endpoint) == 0
      && length(data.aws_ssm_parameter.alert_email) == 0
      && length(aws_sns_topic_subscription.paging) == 0
      && length(aws_sns_topic_subscription.email) == 0
    )
    error_message = "with no parameter named, nothing may be read or subscribed"
  }
}

run "the_paging_url_subscribes_each_paged_topic_over_https" {
  command = plan

  variables {
    paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"
  }

  override_data {
    target = data.aws_ssm_parameter.paging_endpoint[0]
    values = {
      type  = "String"
      value = "https://events.example.com/integration/abc123/enqueue"
    }
  }

  assert {
    condition     = output.paged_topic_arns == var.paged_topic_arns
    error_message = "the paging URL must subscribe exactly the paged topics, each on its own key"
  }

  assert {
    condition = alltrue([
      for s in aws_sns_topic_subscription.paging :
      s.protocol == "https" && s.endpoint_auto_confirms && s.endpoint == "https://events.example.com/integration/abc123/enqueue"
    ])
    error_message = "each paging subscription must deliver over HTTPS to the parameter's URL and wait for the endpoint to confirm"
  }

  assert {
    condition     = length(aws_sns_topic_subscription.email) == 0
    error_message = "no email parameter named, so no email subscription"
  }
}

run "the_alert_email_subscribes_each_emailed_topic" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/production/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call@example.com"
    }
  }

  assert {
    condition     = output.emailed_topic_arns == var.emailed_topic_arns
    error_message = "the alert email must subscribe exactly the emailed topics"
  }

  assert {
    condition = alltrue([
      for s in aws_sns_topic_subscription.email :
      s.protocol == "email" && s.endpoint == "on-call@example.com"
    ])
    error_message = "each email subscription must deliver to the parameter's address"
  }

  assert {
    condition     = nonsensitive(output.alert_emails) == ["on-call@example.com"]
    error_message = "alert_emails must carry the address, for a caller that hands it to a service directly"
  }
}

# A paging parameter named with no topic to page still reads, and so still
# checks, the parameter.
run "a_paging_parameter_with_no_topics_is_still_checked" {
  command = plan

  variables {
    paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"
    paged_topic_arns          = {}
  }

  override_data {
    target = data.aws_ssm_parameter.paging_endpoint[0]
    values = {
      type  = "String"
      value = "http://events.example.com/integration/abc123/enqueue"
    }
  }

  expect_failures = [data.aws_ssm_parameter.paging_endpoint]
}

run "a_paging_url_that_is_not_https_is_refused" {
  command = plan

  variables {
    paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"
  }

  override_data {
    target = data.aws_ssm_parameter.paging_endpoint[0]
    values = {
      type  = "String"
      value = "http://events.example.com/integration/abc123/enqueue"
    }
  }

  expect_failures = [data.aws_ssm_parameter.paging_endpoint]
}

run "a_securestring_paging_parameter_is_refused" {
  command = plan

  variables {
    paging_endpoint_parameter = "/eks-agent-platform/production/alerts/pager_url"
  }

  override_data {
    target = data.aws_ssm_parameter.paging_endpoint[0]
    values = {
      type  = "SecureString"
      value = "https://events.example.com/integration/abc123/enqueue"
    }
  }

  expect_failures = [data.aws_ssm_parameter.paging_endpoint]
}

run "an_email_parameter_that_is_not_an_address_is_refused" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/production/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "String"
      value = "on-call"
    }
  }

  expect_failures = [data.aws_ssm_parameter.alert_email]
}

run "a_securestring_email_parameter_is_refused" {
  command = plan

  variables {
    alert_email_parameter = "/eks-agent-platform/production/alerts/email"
  }

  override_data {
    target = data.aws_ssm_parameter.alert_email[0]
    values = {
      type  = "SecureString"
      value = "on-call@example.com"
    }
  }

  expect_failures = [data.aws_ssm_parameter.alert_email]
}
