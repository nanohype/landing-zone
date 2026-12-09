locals {
  # The account's home region. The org SCP `guardrail-region-lock` on the OU
  # holding the account denies every action whose aws:RequestedRegion is not us-east-1, so this is
  # the only region a leaf in this account can be applied into.
  #
  # github-oidc lives here for a reason that outlives that SCP: the IAM roles and
  # the OIDC provider it manages are account-global, not regional. Pinning an
  # account-global resource to a region is a claim the resource does not make.
  region = "us-east-1"
}
