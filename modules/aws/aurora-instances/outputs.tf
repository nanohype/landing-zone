output "instances" {
  description = "The cluster's instances, for the rds-aurora module's `instances` input: \"one\", then \"reader-1\" onwards, each with the zone it sits in or is created in. Where the cluster runs no readers, \"one\" carries no zone and AWS keeps or chooses its own."
  value       = { for k in local.keys : k => { availability_zone = var.readers > 0 ? local.zones[k] : null } }
}

output "availability_zones" {
  description = "The zone of each instance, keyed as in `instances`: null where the cluster runs no readers and the zone is AWS's choice."
  value       = { for k in local.keys : k => var.readers > 0 ? local.zones[k] : null }
}
