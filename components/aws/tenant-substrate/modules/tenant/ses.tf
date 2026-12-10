################################################################################
# SES sending domain
#
# A Platform that declares the `ses` capability (spec.identity.capabilities)
# sends mail from a subdomain of its own, <platform>.<the environment's public
# domain>, never from the environment's domain or the apex. One SES identity is
# one owner, so each tenant's identity is its own: a tenant's FromAddress grant,
# which the operator conditions on `*@<this domain>`, reaches no other tenant's
# mail and none of the account's.
#
# The identity is verified with Easy DKIM: SES hands out three selectors, and
# their CNAMEs go into the environment's zone, which the dns component owns
# (ses-dkim). SES verifies the domain once they resolve, and signs every
# message it sends from it with a 2048-bit key.
#
# The binding is published last, at /eks-agent-platform/<cluster>/<platform>/
# ses/domain, the key the operator reads (sesDomainParamPath). Until it exists
# the operator grants the tenant no SES statement at all, so a tenant whose
# identity is not here can send as no one.
#
# No custom MAIL FROM domain, SPF record or DMARC record is made, on purpose.
# SES sends with its own MAIL FROM, so SPF passes for amazonses.com, and DMARC
# passes on DKIM alone: every message is signed with this domain's own key, so
# the DKIM domain aligns with the From address. The subdomain's DMARC policy is
# the parent domain's sp= tag (p= when it sets none), which the zone's owner
# keeps.
################################################################################

locals {
  ses_domain = var.ses ? "${var.tenant_id}.${var.ses_parent_domain}" : null
}

resource "aws_sesv2_email_identity" "sending" {
  count          = var.ses ? 1 : 0
  email_identity = local.ses_domain

  dkim_signing_attributes {
    next_signing_key_length = "RSA_2048_BIT"
  }

  tags = local.tenant_tags
}

module "ses_dkim" {
  count  = var.ses ? 1 : 0
  source = "./ses-dkim"

  zone_id = var.ses_hosted_zone_id
  domain  = local.ses_domain
  tokens  = aws_sesv2_email_identity.sending[0].dkim_signing_attributes[0].tokens
}

resource "aws_ssm_parameter" "ses_domain" {
  count = var.ses ? 1 : 0
  name  = "/eks-agent-platform/${var.cluster_name}/${var.tenant_id}/ses/domain"
  # String, not SecureString: a domain is not a secret, and the read-only plan
  # and drift roles hold no kms:Decrypt.
  type  = "String"
  value = local.ses_domain
  tags  = local.tenant_tags

  # The operator grants sending the moment it reads this; publish it once the
  # records that verify the domain exist.
  depends_on = [module.ses_dkim]
}
