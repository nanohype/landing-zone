output "records" {
  description = "Each DKIM CNAME, name to value."
  value       = { for r in aws_route53_record.selector : r.name => one(r.records) }
}
