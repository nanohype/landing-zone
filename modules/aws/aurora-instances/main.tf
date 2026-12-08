# The zone of each instance an Aurora cluster runs: its first instance, "one",
# and one reader per replica asked for, "reader-1" onwards. The caller builds
# the rds-aurora module's `instances` input from them.
#
# A reader is a failover target for the loss of the writer's zone only if it is
# in another zone, and AWS puts an instance created with no zone in a random one,
# which can be the writer's. So where a cluster runs readers, every instance is
# given its zone. An instance's zone is also fixed for its life: changing it
# forces a replacement, which rds-aurora makes create-before-destroy under the
# same identifier, and AWS refuses a second instance of that name. So an instance
# the cluster already runs keeps the zone it is in, as read from AWS at plan, and
# only a new instance is placed. New instances are placed one at a time, each in
# the zone the cluster's instances then occupy least, the earlier zone in
# availability_zones where two are occupied equally.

locals {
  keys = concat(["one"], [for i in range(var.readers) : "reader-${i + 1}"])

  # RDS stores identifiers in lowercase, whatever case they were created with.
  instance_prefix = lower("${var.cluster_identifier}-")
}

# Read only where the cluster runs readers, so a single-instance cluster plans
# exactly as it did before readers existed and reads nothing from AWS. A cluster
# that does not exist yet matches no instance.
data "aws_db_instances" "cluster" {
  count = var.readers > 0 ? 1 : 0

  filter {
    name   = "db-cluster-id"
    values = [lower(var.cluster_identifier)]
  }
}

data "aws_db_instance" "existing" {
  for_each = toset(flatten(data.aws_db_instances.cluster[*].instance_identifiers))

  db_instance_identifier = each.value
}

locals {
  # The zone of each instance the cluster already runs and still asks for. An
  # instance it no longer asks for is about to be destroyed, so it neither keeps
  # a zone nor counts towards one.
  kept = {
    for id, instance in data.aws_db_instance.existing :
    trimprefix(id, local.instance_prefix) => instance.availability_zone
    if contains(local.keys, trimprefix(id, local.instance_prefix))
  }

  new_keys = [for k in local.keys : k if !contains(keys(local.kept), k)]

  # How many of the kept instances each zone holds.
  held = {
    for zone in var.availability_zones :
    zone => length([for z in values(local.kept) : z if z == zone])
  }

  # The places a new instance can take, as "<count> <position> <zone>": a zone
  # holding n instances offers count n, then n + 1, and so on, one per new
  # instance. Placing new instances one at a time, each where the fewest are,
  # takes these places in order of count and then of the zone's position in
  # availability_zones, so the first new instance takes the first place, the
  # second the second, and so on. Both numbers are zero-padded, so a string
  # sort puts them in that order.
  places = sort(flatten([
    for position, zone in var.availability_zones : [
      for count in range(local.held[zone], local.held[zone] + length(local.new_keys)) :
      format("%02d %02d %s", count, position, zone)
    ]
  ]))

  zones = merge(
    local.kept,
    { for i, k in local.new_keys : k => split(" ", local.places[i])[2] },
  )
}
