output "aurora_endpoint" {
  description = "Aurora cluster endpoint"
  value       = module.aurora.cluster_endpoint
}

output "aurora_port" {
  description = "Aurora cluster port"
  value       = module.aurora.cluster_port
}

output "s3_deepstorage" {
  description = "Deep storage S3 bucket name"
  value       = module.deepstorage_bucket.s3_bucket_id
}

output "s3_indexlogs" {
  description = "Index logs S3 bucket name"
  value       = module.indexlogs_bucket.s3_bucket_id
}

output "s3_msq" {
  description = "MSQ results S3 bucket name"
  value       = module.msq_bucket.s3_bucket_id
}

output "historical_role_arn" {
  description = "Pod Identity role ARN for historical nodes"
  value       = module.historical_irsa.iam_role_arn
}

output "ingestion_role_arn" {
  description = "Pod Identity role ARN for ingestion nodes"
  value       = module.ingestion_irsa.iam_role_arn
}

output "query_role_arn" {
  description = "Pod Identity role ARN for query nodes"
  value       = module.query_irsa.iam_role_arn
}

output "msk_bootstrap" {
  description = "MSK bootstrap servers (if enabled)"
  value       = var.tenant_config.msk_enabled ? aws_msk_serverless_cluster.this[0].arn : null
}

output "ingestion_policy_json" {
  description = "Rendered inline IAM policy JSON for the ingestion role. Lets tests assert the kafka-cluster scoping."
  value       = module.ingestion_irsa.role_policy_json
}

output "msk_client_policy_json" {
  description = "Rendered inline IAM policy JSON for the MSK client role (null when msk disabled)."
  value       = try(module.msk_client_irsa[0].role_policy_json, null)
}

output "pod_identity_service_accounts" {
  description = <<-EOT
    The ServiceAccount name each Pod Identity association binds, keyed by role. Published
    so the binding is assertable: an association naming a ServiceAccount that does not
    exist is created without error and simply never attaches, so the pod runs on the node
    role and the failure surfaces only as AccessDenied on a data path.

    The names this must match are produced by eks-gitops
    catalog/druid/chart/templates/serviceaccount.yaml.
  EOT
  value       = local.chart_service_accounts
}

output "permissions_boundaries" {
  description = "The permissions boundary each of the tenant's workload identities carries, keyed by identity (null when none, msk_client only when it exists). Lets the component's tests check that a boundary reached every role."
  value = merge({
    historical = module.historical_irsa.permissions_boundary
    ingestion  = module.ingestion_irsa.permissions_boundary
    query      = module.query_irsa.permissions_boundary
  }, { for m in module.msk_client_irsa : "msk_client" => m.permissions_boundary })
}

output "aurora_instances" {
  description = "The metadata store's Aurora instances and the zone each sits in (one, reader-1, ...). With no readers the one instance's zone is left to AWS, shown as null."
  value       = module.aurora_instances.availability_zones
}

output "aurora_promotion_tiers" {
  description = "The promotion tier each of the metadata store's Aurora instances is created in, as rds-aurora plans the instance, keyed as aurora_instances is."
  value       = { for key, instance in module.aurora.cluster_instances : key => instance.promotion_tier }
}
