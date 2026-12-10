################################################################################
# SES sending domains
#
# A tenant whose Platform declares the ses capability sends from
# <tenant>.<the environment's domain> (modules/tenant/ses.tf). The parent is the
# domain the dns component publishes at /eks-agent-platform/<environment>/dns/
# domain_filter, and the DKIM records go into that domain's public zone, which
# dns owns. Read from SSM, the way cluster-bootstrap reads it, rather than as a
# terragrunt output: only while some tenant sends does anything here need dns,
# so a substrate with no sending tenant plans where dns was never applied, as in
# the e2e run.
#
# enable_ses_sending holds sending off in an account whose mail must stay its
# owner's alone. Held, a Platform's ses declaration still reaches var.tenants,
# nothing here verifies a domain for it, and the operator, which finds no
# domain to scope a grant to, grants it no SES. The check says so at every plan.
################################################################################

locals {
  ses_sending = var.enable_ses_sending && anytrue([for t in values(var.tenants) : t.ses])
}

data "aws_ssm_parameter" "environment_domain" {
  count = local.ses_sending ? 1 : 0
  name  = "/eks-agent-platform/${var.environment}/dns/domain_filter"
}

data "aws_route53_zone" "environment" {
  count = local.ses_sending ? 1 : 0
  # insecure_value, not value: the parameter is a String holding a public name,
  # and value would mark every name and record built from it sensitive.
  name         = data.aws_ssm_parameter.environment_domain[0].insecure_value
  private_zone = false
}

check "ses_sending_held" {
  assert {
    condition     = var.enable_ses_sending || !anytrue([for t in values(var.tenants) : t.ses])
    error_message = "enable_ses_sending holds SES sending off here, so ${join(", ", sort([for k, t in var.tenants : k if t.ses]))} declare ses and get no sending domain, and the operator grants them no SES."
  }
}
