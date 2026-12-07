# One account's alert recipients. Who an alert reaches is an estate value and
# this repository is public, so the recipients live in the account's SSM
# parameter store, written once by the owner (docs/operations.md, Alert
# recipients), and a component names the parameters. This module reads them and
# subscribes them to the topics the component passes in.
#
# The parameters are String, not SecureString: the read-only plan and drift roles
# hold no kms:Decrypt, so a SecureString would plan under the deploy role and
# fail under drift. The values are sensitive all the same, because the data
# source marks them so, and no plan shows them.

data "aws_ssm_parameter" "paging_endpoint" {
  count = var.paging_endpoint_parameter != "" ? 1 : 0
  name  = var.paging_endpoint_parameter

  lifecycle {
    postcondition {
      condition     = self.type == "String"
      error_message = "${var.paging_endpoint_parameter} must be a String parameter: the read-only plan and drift roles cannot decrypt a SecureString."
    }
    postcondition {
      condition     = startswith(self.value, "https://")
      error_message = "${var.paging_endpoint_parameter} must hold an https:// URL: SNS reaches a paging service over HTTPS."
    }
  }
}

data "aws_ssm_parameter" "alert_email" {
  count = var.alert_email_parameter != "" ? 1 : 0
  name  = var.alert_email_parameter

  lifecycle {
    postcondition {
      condition     = self.type == "String"
      error_message = "${var.alert_email_parameter} must be a String parameter: the read-only plan and drift roles cannot decrypt a SecureString."
    }
    postcondition {
      condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", self.value))
      error_message = "${var.alert_email_parameter} must hold one email address."
    }
  }
}

# Keyed by the caller's fixed names, never by the sensitive endpoint.
resource "aws_sns_topic_subscription" "paging" {
  for_each = var.paging_endpoint_parameter != "" ? var.paged_topic_arns : {}

  topic_arn = each.value
  protocol  = "https"
  endpoint  = data.aws_ssm_parameter.paging_endpoint[0].value

  # A paging service confirms its own subscription. The apply waits for that,
  # so an endpoint that never confirms fails the apply rather than leaving a
  # pending subscription that delivers nothing.
  endpoint_auto_confirms = true
}

# AWS emails a confirmation link, and the address receives nothing until it is
# followed.
resource "aws_sns_topic_subscription" "email" {
  for_each = var.alert_email_parameter != "" ? var.emailed_topic_arns : {}

  topic_arn = each.value
  protocol  = "email"
  endpoint  = data.aws_ssm_parameter.alert_email[0].value
}
