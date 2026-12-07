variable "cluster_identifier" {
  description = "The Aurora cluster's identifier: the rds-aurora module's `name`, which names each of its instances \"<cluster_identifier>-<key>\". That name is how an instance the cluster already runs is recognised."
  type        = string
}

variable "availability_zones" {
  description = "The zones the cluster's DB subnet group spans, each once, in the order a new instance takes them when they are equally occupied."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) > 0 && length(distinct(var.availability_zones)) == length(var.availability_zones)
    error_message = "availability_zones must name at least one zone, and each zone once."
  }
}

variable "readers" {
  description = "Aurora replicas the cluster runs beside its first instance, 0 to 15. At 0 the first instance is left wherever AWS puts it, and nothing is read from AWS."
  type        = number

  validation {
    condition     = var.readers >= 0 && var.readers <= 15 && floor(var.readers) == var.readers
    error_message = "readers must be a whole number from 0 to 15: Aurora takes up to 15 replicas."
  }
}
