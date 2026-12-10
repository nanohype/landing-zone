# The three Easy DKIM selectors of one SES identity, each a CNAME in the zone
# that holds the identity's domain: <selector>._domainkey.<domain> to
# <selector>.dkim.amazonses.com. SES verifies the domain once they resolve.
#
# A module of its own because the selectors exist only once SES has created the
# identity, inside a block (dkim_signing_attributes) a test can neither mock nor
# override: here they are an input, so a test can pass real ones and pin every
# record. AWS always hands out three, so the records are counted rather than
# iterated, and the count is known before the selectors are.
resource "aws_route53_record" "selector" {
  count   = 3
  zone_id = var.zone_id
  name    = "${var.tokens[count.index]}._domainkey.${var.domain}"
  type    = "CNAME"
  ttl     = 1800
  records = ["${var.tokens[count.index]}.dkim.amazonses.com"]
}
