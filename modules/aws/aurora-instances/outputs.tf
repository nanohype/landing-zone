output "availability_zones" {
  description = "The zone of each of the cluster's instances, keyed as rds-aurora's `instances` input takes them: \"one\", then \"reader-1\" onwards. Null where the cluster runs no readers, which leaves the one instance's zone to AWS, as before readers existed."
  value       = { for k in local.keys : k => var.readers > 0 ? local.zones[k] : null }
}
