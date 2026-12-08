# Unit tests for the aurora-instances module: which zone each of an Aurora
# cluster's instances sits in.
#
# A reader is a failover target for the loss of the writer's zone only if it is
# in another zone, and an instance can never be moved: a changed zone forces a
# replacement that rds-aurora makes create-before-destroy under the same name,
# which AWS refuses. Four properties follow, and each is asserted below:
#
#   1. A cluster with no readers plans exactly as before readers existed: one
#      instance, no zone given, nothing read from AWS.
#   2. A new cluster's instances take distinct zones, in zone order.
#   3. An instance the cluster already runs keeps the zone it is in, wherever
#      that is: in particular a writer created before readers existed, in
#      whatever zone AWS chose for it.
#   4. New instances are placed one at a time, each in the zone the cluster's
#      instances then occupy least, and an instance about to be removed counts
#      towards none.
#
# Runs at command = plan against a mocked AWS provider, whose default for the
# cluster's instance list is empty: a cluster that does not exist yet.

mock_provider "aws" {}

variables {
  cluster_identifier = "production-acme-main"
  availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
  readers            = 1
}

run "a_cluster_with_no_readers_plans_as_before_and_reads_nothing" {
  command = plan

  variables {
    readers = 0
  }

  assert {
    condition     = output.availability_zones == { one = tostring(null) }
    error_message = "A cluster with no readers must give rds-aurora one instance with no zone, as it did before readers existed: a zone given to an existing writer forces its replacement."
  }

  assert {
    condition     = length(data.aws_db_instances.cluster) == 0
    error_message = "A cluster with no readers must read nothing from AWS."
  }
}

run "a_new_cluster_spreads_its_instances_in_zone_order" {
  command = plan

  variables {
    readers = 2
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1a", "reader-1" = "us-east-1b", "reader-2" = "us-east-1c" }
    error_message = "A new cluster's instances must take distinct zones in zone order, got ${jsonencode(output.availability_zones)}."
  }
}

run "an_existing_writer_keeps_its_zone_and_its_reader_goes_elsewhere" {
  command = plan

  override_data {
    target = data.aws_db_instances.cluster
    values = { instance_identifiers = ["production-acme-main-one"] }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-one"]
    values = { availability_zone = "us-east-1c" }
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1c", "reader-1" = "us-east-1a" }
    error_message = "A writer AWS placed in us-east-1c must stay there and its new reader go to the first other zone, got ${jsonencode(output.availability_zones)}."
  }
}

run "a_new_reader_takes_the_zone_no_instance_holds" {
  command = plan

  variables {
    readers = 2
  }

  override_data {
    target = data.aws_db_instances.cluster
    values = { instance_identifiers = ["production-acme-main-one", "production-acme-main-reader-1"] }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-one"]
    values = { availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-reader-1"]
    values = { availability_zone = "us-east-1a" }
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1c", "reader-1" = "us-east-1a", "reader-2" = "us-east-1b" }
    error_message = "Existing instances must keep their zones and a second reader take the one zone left, got ${jsonencode(output.availability_zones)}."
  }
}

run "an_instance_about_to_be_removed_counts_towards_no_zone" {
  command = plan

  # reader-2 exists in us-east-1b but is no longer asked for. Counted, it would
  # push the new reader-1 out of us-east-1b and into us-east-1c.
  override_data {
    target = data.aws_db_instances.cluster
    values = { instance_identifiers = ["production-acme-main-one", "production-acme-main-reader-2"] }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-one"]
    values = { availability_zone = "us-east-1a" }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-reader-2"]
    values = { availability_zone = "us-east-1b" }
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1a", "reader-1" = "us-east-1b" }
    error_message = "An instance no longer asked for must neither keep a zone nor count towards one, got ${jsonencode(output.availability_zones)}."
  }
}

run "new_readers_are_placed_one_at_a_time_where_fewest_are" {
  command = plan

  # The cluster runs two instances in us-east-1a and asks for three more. Placed
  # one at a time, they go to us-east-1b, us-east-1c, then us-east-1b again:
  # two, two and one. Taking the zones once in least-occupied order instead
  # would put the third in us-east-1a: three, one and one.
  variables {
    readers = 4
  }

  override_data {
    target = data.aws_db_instances.cluster
    values = { instance_identifiers = ["production-acme-main-one", "production-acme-main-reader-1"] }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-one"]
    values = { availability_zone = "us-east-1a" }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-reader-1"]
    values = { availability_zone = "us-east-1a" }
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1a", "reader-1" = "us-east-1a", "reader-2" = "us-east-1b", "reader-3" = "us-east-1c", "reader-4" = "us-east-1b" }
    error_message = "Each new reader must go to the zone then holding fewest instances, got ${jsonencode(output.availability_zones)}."
  }
}

run "more_instances_than_zones_wrap_to_the_least_occupied" {
  command = plan

  variables {
    readers = 4
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1a", "reader-1" = "us-east-1b", "reader-2" = "us-east-1c", "reader-3" = "us-east-1a", "reader-4" = "us-east-1b" }
    error_message = "Instances beyond the zone count must wrap round the zones in order, got ${jsonencode(output.availability_zones)}."
  }
}

run "an_identifier_created_in_mixed_case_still_matches" {
  command = plan

  # RDS stores identifiers in lowercase. Unmatched, the writer would count as new
  # and be given a zone, which forces its replacement.
  variables {
    cluster_identifier = "Production-Acme-Main"
  }

  override_data {
    target = data.aws_db_instances.cluster
    values = { instance_identifiers = ["production-acme-main-one"] }
  }
  override_data {
    target = data.aws_db_instance.existing["production-acme-main-one"]
    values = { availability_zone = "us-east-1c" }
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1c", "reader-1" = "us-east-1a" }
    error_message = "An identifier given in mixed case must still match the instance RDS lists in lowercase, got ${jsonencode(output.availability_zones)}."
  }
}

run "a_single_zone_places_every_instance_in_it" {
  command = plan

  variables {
    availability_zones = ["us-east-1a"]
    readers            = 2
  }

  assert {
    condition     = output.availability_zones == { one = "us-east-1a", "reader-1" = "us-east-1a", "reader-2" = "us-east-1a" }
    error_message = "With one zone every instance must sit in it, got ${jsonencode(output.availability_zones)}."
  }
}

run "rejects_more_than_fifteen_readers" {
  command = plan

  variables {
    readers = 16
  }

  expect_failures = [var.readers]
}

run "rejects_a_fractional_reader_count" {
  command = plan

  variables {
    readers = 1.5
  }

  expect_failures = [var.readers]
}

run "rejects_a_negative_reader_count" {
  command = plan

  variables {
    readers = -1
  }

  expect_failures = [var.readers]
}

run "rejects_no_zones" {
  command = plan

  variables {
    availability_zones = []
  }

  expect_failures = [var.availability_zones]
}

run "rejects_a_repeated_zone" {
  command = plan

  variables {
    availability_zones = ["us-east-1a", "us-east-1a"]
  }

  expect_failures = [var.availability_zones]
}
