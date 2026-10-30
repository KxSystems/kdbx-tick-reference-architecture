# DRAFT — outputs consumed when installing the Helm chart / seeding data.

output "region" {
  value = var.region
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "configure_kubectl" {
  description = "Run this to populate ~/.kube/config."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "ecr_repository_urls" {
  description = "Push images here (keyed by var.ecr_images); use as image.repository, cuvs.image.repository, ingest.image.repository, enrichJob.image.repository and mcpImage.repository in values-eks.yaml."
  value       = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "efs_file_system_id" {
  value = aws_efs_file_system.tplogs.id
}

output "fsx_file_system_id" {
  value = aws_fsx_lustre_file_system.hdb.id
}

output "storage_class_names" {
  description = "Feed into storage.tplogs.storageClassName / storage.hdb.storageClassName."
  value = {
    tplogs   = kubernetes_storage_class_v1.efs_sc.metadata[0].name
    hdb      = kubernetes_storage_class_v1.fsx_sc.metadata[0].name
    hf_cache = kubernetes_storage_class_v1.efs_sc.metadata[0].name
  }
}

output "s3_buckets" {
  value = {
    source = aws_s3_bucket.source.bucket
    models = aws_s3_bucket.models.bucket
  }
}

output "kdb_license_secret_arn" {
  value = aws_secretsmanager_secret.kdb_license.arn
}

output "data_seed_role_arn" {
  description = "Annotate the seed Job's service account with this."
  value       = module.data_seed_irsa.iam_role_arn
}

output "route53_zone_id" {
  value = try(aws_route53_zone.private[0].zone_id, null)
}

output "eks_cluster_log_group_name" {
  value = aws_cloudwatch_log_group.eks_cluster.name
}

output "app_log_group_name" {
  value = try(aws_cloudwatch_log_group.app[0].name, null)
}

output "amp_workspace_id" {
  value = try(aws_prometheus_workspace.this[0].id, null)
}

output "amp_workspace_endpoint" {
  value = try(aws_prometheus_workspace.this[0].prometheus_endpoint, null)
}

output "grafana_workspace_endpoint" {
  value = try(aws_grafana_workspace.this[0].endpoint, null)
}

output "backup_vault_name" {
  value = try(aws_backup_vault.this[0].name, null)
}

output "private_ca_arn" {
  description = "ARN of the created or BYO private CA (empty if neither enable_private_ca nor private_ca_arn is set)."
  value       = try(local.private_ca_arn, null)
}

output "cert_manager_cluster_issuer_name" {
  description = "Point the Helm chart's tls.issuerName (values-eks.yaml) at this once the ClusterIssuer is created (see tls.tf)."
  value       = try(local.cluster_issuer_name, null)
}
