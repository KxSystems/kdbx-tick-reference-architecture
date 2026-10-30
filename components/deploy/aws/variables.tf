# DRAFT — all values are placeholders. Override via terraform.tfvars.

variable "region" {
  description = "AWS region. Matches values-eks.yaml (eu-west-1)."
  type        = string
  default     = "eu-west-1"
}

variable "project" {
  description = "Name prefix for all resources."
  type        = string
  default     = "dual-mode"
}

variable "environment" {
  description = "Deployment environment (dev/staging/prod)."
  type        = string
  default     = "dev"
}

variable "ecr_images" {
  description = "ECR repositories to create: one per image the deploy component builds (docker/core|gpu|ingest|enrich|mcp.Dockerfile), named as the chart's image.repository defaults."
  type        = list(string)
  default     = ["kdbx-tick", "kdbx-tick-gpu", "kdbx-tick-ingest", "kdbx-tick-enrich", "kdbx-tick-mcp"]
}

# ── Networking ───────────────────────────────────────────────────────────────
variable "vpc_cidr" {
  description = "CIDR for the VPC. PLACEHOLDER — align with the bank's IPAM."
  type        = string
  default     = "10.20.0.0/16"
}

variable "az_count" {
  description = "Number of AZs to spread private/public subnets across."
  type        = number
  default     = 3
}

variable "enable_nat_gateway" {
  description = "Single NAT GW (cost) vs one-per-AZ (HA). Draft uses single."
  type        = bool
  default     = true
}

variable "single_nat_gateway" {
  type    = bool
  default = true
}

# ── EKS ──────────────────────────────────────────────────────────────────────
variable "cluster_version" {
  description = "EKS control-plane version."
  type        = string
  default     = "1.30"
}

variable "cluster_endpoint_public_access" {
  description = "Expose the API server publicly. Banks typically want false + VPN/DirectConnect."
  type        = bool
  default     = false
}

variable "node_instance_types" {
  description = <<-EOT
    Instance types for the managed node group. q processes are memory-heavy
    (see REQUIREMENTS.md) — memory-optimised families are a good default.
    PLACEHOLDER — size for resources.requests x ~15 pods at 2 triplets.
  EOT
  type        = list(string)
  default     = ["r6i.2xlarge"]
}

variable "node_group_min_size" {
  type    = number
  default = 2
}

variable "node_group_max_size" {
  type    = number
  default = 6
}

variable "node_group_desired_size" {
  type    = number
  default = 3
}

variable "node_disk_size" {
  description = "EBS root volume (GiB) per node."
  type        = number
  default     = 100
}

# ── GPU node group ─────────────────────────────────────────────────────────
# DRAFT — capacity for the EXTERNAL NVIDIA nv-ingest + embedding NIM pods (their
# own AIQ-owned Helm charts, not vendored here). Scales from zero by default.
variable "gpu_node_instance_types" {
  description = "Instance types for the GPU node group (NVIDIA NIM pods)."
  type        = list(string)
  default     = ["g6e.12xlarge"]
}

variable "gpu_node_group_min_size" {
  type    = number
  default = 0
}

variable "gpu_node_group_max_size" {
  type    = number
  default = 2
}

variable "gpu_node_group_desired_size" {
  type    = number
  default = 0
}

# ── Storage ──────────────────────────────────────────────────────────────────
variable "fsx_storage_capacity" {
  description = "FSx for Lustre capacity (GiB). Must be a multiple of 1200 for SSD."
  type        = number
  default     = 1200
}

variable "fsx_deployment_type" {
  description = "PERSISTENT_2 for durable HDB storage, SCRATCH_2 for ephemeral."
  type        = string
  default     = "PERSISTENT_2"
}

variable "fsx_per_unit_throughput" {
  description = "MB/s/TiB for PERSISTENT_2 (125/250/500/1000)."
  type        = number
  default     = 250
}

variable "enable_gp3_storage_class" {
  description = "Create a gp3 StorageClass. Without it, ReadWriteOnce PVCs land on the legacy gp2 default."
  type        = bool
  default     = true
}

variable "gp3_storage_class_is_default" {
  description = "Mark gp3 as the cluster-default StorageClass (see storage.tf's caveat about the pre-existing gp2 default)."
  type        = bool
  default     = true
}

variable "enable_s3_lifecycle" {
  description = "Lifecycle rules on the source/models buckets (noncurrent-version expiry, multipart abort, IA/Glacier transition)."
  type        = bool
  default     = true
}

variable "s3_noncurrent_version_expiration_days" {
  description = "Days before a noncurrent object version in the (versioned) source bucket expires."
  type        = number
  default     = 90
}

variable "s3_abort_incomplete_multipart_days" {
  description = "Days before an incomplete multipart upload is aborted, on both buckets."
  type        = number
  default     = 7
}

variable "s3_transition_to_ia_days" {
  description = "Days before a source object transitions to STANDARD_IA."
  type        = number
  default     = 30
}

variable "s3_transition_to_glacier_days" {
  description = "Days before a source object transitions to GLACIER."
  type        = number
  default     = 90
}

# ── DNS / TLS (for the ALB ingress) ────────────────────────────────────────────
variable "route53_zone_name" {
  description = "Private hosted zone for dual-mode.internal hostnames. PLACEHOLDER."
  type        = string
  default     = "dual-mode.internal"
}

variable "create_route53_zone" {
  description = "Create the private zone, or assume it already exists."
  type        = bool
  default     = true
}

variable "acm_certificate_arn" {
  description = "Pre-existing ACM cert ARN for HTTPS on the ALB. Empty = HTTP only (draft)."
  type        = string
  default     = ""
}

# ── Application ────────────────────────────────────────────────────────────────
variable "namespace" {
  description = "Kubernetes namespace the Helm chart is released into."
  type        = string
  default     = "dual-mode"
}

variable "kdb_license_secret_name" {
  description = "Secrets Manager secret holding the kdb-x k4.lic (base64)."
  type        = string
  default     = "dual-mode/k4-license"
}

variable "tags" {
  description = "Extra tags merged into default_tags."
  type        = map(string)
  default     = {}
}

# ── Observability ────────────────────────────────────────────────────────────
variable "cluster_enabled_log_types" {
  description = "EKS control-plane log types shipped to CloudWatch."
  type        = list(string)
  default     = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
}

variable "enable_eks_secrets_encryption" {
  description = "Envelope-encrypt k8s Secrets with a module-managed KMS key."
  type        = bool
  default     = true
}

variable "eks_log_retention_days" {
  description = "Retention for the EKS control-plane log group."
  type        = number
  default     = 90
}

variable "app_log_retention_days" {
  description = "Retention for the application (Fluent Bit) log group."
  type        = number
  default     = 30
}

variable "enable_log_encryption" {
  description = "KMS-encrypt the CloudWatch log groups. Cheap (~$1/mo for the CMK)."
  type        = bool
  default     = true
}

variable "enable_managed_prometheus" {
  description = "Create the AMP workspace (+ scraper/remote-write). COSTS WHILE IDLE — off by default."
  type        = bool
  default     = false
}

variable "metrics_mode" {
  description = "\"amp-scraper\" (AWS-managed collector, annotation-based) or \"kube-prometheus-stack\" (in-cluster, consumes ServiceMonitor/PodMonitor CRs). Only relevant when enable_managed_prometheus = true."
  type        = string
  default     = "amp-scraper"
}

variable "enable_managed_grafana" {
  description = "Create an Amazon Managed Grafana workspace. Needs IAM Identity Center (org-level decision) and BILLS WHILE IDLE — off by default."
  type        = bool
  default     = false
}

variable "enable_log_shipping" {
  description = "Ship container logs to CloudWatch via aws-for-fluent-bit."
  type        = bool
  default     = true
}

variable "enable_dcgm_exporter" {
  description = "Install the NVIDIA DCGM exporter DaemonSet on the gpu node group for GPU metrics."
  type        = bool
  default     = true
}

# ── TLS ──────────────────────────────────────────────────────────────────────
variable "enable_cert_manager" {
  description = "Install cert-manager. Edge/ALB TLS still terminates outside app code — see tls.tf's banner."
  type        = bool
  default     = true
}

variable "enable_private_ca" {
  description = "Create an AWS Private CA (ROOT) for in-mesh/ingress cert issuance. ~$400/MONTH STANDING CHARGE — off by default; KDBX may supply an existing corporate CA via private_ca_arn instead."
  type        = bool
  default     = false
}

variable "private_ca_validity_years" {
  description = "Validity period for the self-signed root cert, when enable_private_ca = true."
  type        = number
  default     = 10
}

variable "private_ca_arn" {
  description = "ARN of an existing (BYO/corporate) private CA. Used by aws-privateca-issuer when enable_private_ca = false."
  type        = string
  default     = ""
}

variable "enable_aws_privateca_issuer" {
  description = "Install the aws-privateca-issuer cert-manager plugin. Needs either enable_private_ca = true or private_ca_arn set."
  type        = bool
  default     = false
}

# ── Backup ───────────────────────────────────────────────────────────────────
variable "enable_backup" {
  description = "AWS Backup vault/plan/selection for the EFS + FSx filesystems."
  type        = bool
  default     = true
}

variable "backup_daily_schedule" {
  description = "AWS Backup cron schedule for the daily rule."
  type        = string
  default     = "cron(0 6 * * ? *)"
}

variable "backup_daily_cold_storage_after_days" {
  type    = number
  default = 30
}

variable "backup_daily_delete_after_days" {
  type    = number
  default = 90
}

variable "backup_weekly_schedule" {
  description = "AWS Backup cron schedule for the weekly rule."
  type        = string
  default     = "cron(0 6 ? * SUN *)"
}

variable "backup_weekly_cold_storage_after_days" {
  type    = number
  default = 90
}

variable "backup_weekly_delete_after_days" {
  type    = number
  default = 365
}

variable "enable_efs_backup" {
  description = "Enable EFS's native automatic daily backups on the tplogs filesystem."
  type        = bool
  default     = true
}

variable "fsx_automatic_backup_retention_days" {
  description = "FSx native automatic backup retention (days). 0 disables."
  type        = number
  default     = 7
}

variable "fsx_daily_backup_start_time" {
  description = "UTC HH:MM window for the FSx native daily automatic backup."
  type        = string
  default     = "05:00"
}

# ── Autoscaling ──────────────────────────────────────────────────────────────
variable "enable_metrics_server" {
  description = "Install metrics-server — prerequisite for any HPA (rest-gw, mcp)."
  type        = bool
  default     = true
}

variable "enable_cluster_autoscaler" {
  description = "Install cluster-autoscaler + IRSA for the default/gpu managed node groups."
  type        = bool
  default     = true
}

# ── VPC endpoints ────────────────────────────────────────────────────────────
variable "enable_vpc_endpoints" {
  description = "VPC endpoints (S3 gateway + ECR/STS/Secrets Manager/Logs/EKS interface) so pod traffic skips the NAT gateway. Interface endpoints carry an hourly per-AZ charge — off by default."
  type        = bool
  default     = false
}
