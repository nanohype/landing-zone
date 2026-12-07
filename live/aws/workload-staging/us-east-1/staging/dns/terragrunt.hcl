include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/dns.hcl"
  merge_strategy = "deep"
}

locals {
  # This environment's public domain, supplied at deploy time rather than written
  # in this public repository (docs/operations.md, Domains). Unset, it is empty,
  # and the plan refuses it.
  domain = get_env("DNS_DOMAIN", "")
}

inputs = {
  domain_name        = local.domain
  dns_mode           = "create"
  enable_dnssec      = false
  subdomain_prefixes = []

  acm_certificates = {
    wildcard = {
      domain_name               = "*.${local.domain}"
      subject_alternative_names = [local.domain]
    }
  }
}
