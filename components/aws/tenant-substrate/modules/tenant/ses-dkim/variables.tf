variable "zone_id" {
  description = "The hosted zone that holds the domain: the environment's public zone."
  type        = string
}

variable "domain" {
  description = "The SES identity's domain, <tenant>.<the environment's domain>."
  type        = string
}

variable "tokens" {
  description = "The identity's three Easy DKIM selectors, from its dkim_signing_attributes. AWS always hands out three; fewer would fail the plan on the missing index."
  type        = list(string)
}
