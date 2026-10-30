# DRAFT — Phase 3 observability: control-plane logging, metrics, dashboards,
# log shipping, GPU metrics (CONTAINERIZATION.md §9, §11 Phase 3).

# ── EKS control-plane log group ────────────────────────────────────────────────
# EKS creates this log group itself on first `cluster_enabled_log_types` write if
# it doesn't already exist — but then retention is "Never expire" and it isn't
# KMS-encrypted. Owning it in Terraform (and setting create_cloudwatch_log_group
# = false on module.eks in eks.tf) is what makes retention/KMS enforceable.
resource "aws_cloudwatch_log_group" "eks_cluster" {
  name              = "/aws/eks/${local.name}/cluster"
  retention_in_days = var.eks_log_retention_days
  kms_key_id        = var.enable_log_encryption ? aws_kms_key.logs[0].arn : null

  tags = merge(local.tags, { Name = "${local.name}-eks-cluster-logs" })
}

# Shared CMK for CloudWatch Logs (control-plane + app logs). Cheap (~$1/mo) and
# an obvious win, so on by default — unlike the money-while-idle items below.
resource "aws_kms_key" "logs" {
  count               = var.enable_log_encryption ? 1 : 0
  description         = "${local.name} CloudWatch Logs encryption"
  enable_key_rotation = true

  # CloudWatch Logs needs its own key-policy grant to use a customer CMK.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "RootAccount"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "CloudWatchLogs"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.region}.amazonaws.com" }
        Action    = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
        Condition = {
          ArnLike = { "kms:EncryptionContext:aws:logs:arn" = "arn:${local.partition}:logs:${var.region}:${local.account_id}:*" }
        }
      },
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "logs" {
  count         = var.enable_log_encryption ? 1 : 0
  name          = "alias/${local.name}-logs"
  target_key_id = aws_kms_key.logs[0].key_id
}

# ── Metrics: Amazon Managed Prometheus ──────────────────────────────────────────
# Gate: an AMP workspace (+ its scraper) bills while idle, so this whole block
# defaults OFF (var.enable_managed_prometheus = false).
resource "aws_prometheus_workspace" "this" {
  count = var.enable_managed_prometheus ? 1 : 0
  alias = local.name
  tags  = local.tags
}

# Mode "amp-scraper" — AWS-managed collector, no in-cluster Prometheus to run or
# upgrade. It reads the standard `prometheus.io/scrape`, `prometheus.io/port`
# and `prometheus.io/path` POD ANNOTATIONS via kubernetes_sd_configs (role: pod)
# — NOT ServiceMonitor/PodMonitor CRs (those need the Prometheus Operator CRDs,
# which this mode doesn't install). That's exactly what the dual-mode chart is
# designed to emit for; it also emits ServiceMonitor/PodMonitor CRs so the
# alternative mode below works unmodified.
resource "aws_prometheus_scraper" "this" {
  count = var.enable_managed_prometheus && var.metrics_mode == "amp-scraper" ? 1 : 0

  scrape_configuration = <<-EOT
    global:
      scrape_interval: 30s
    scrape_configs:
      - job_name: dual-mode-pods
        kubernetes_sd_configs:
          - role: pod
            namespaces:
              names: ["${var.namespace}"]
        relabel_configs:
          - source_labels: [__meta_kubernetes_pod_annotation_prometheus_io_scrape]
            action: keep
            regex: "true"
          - source_labels: [__address__, __meta_kubernetes_pod_annotation_prometheus_io_port]
            action: replace
            regex: ([^:]+)(?::\d+)?;(\d+)
            replacement: $1:$2
            target_label: __address__
          - source_labels: [__meta_kubernetes_pod_annotation_prometheus_io_path]
            action: replace
            regex: (.+)
            target_label: __metrics_path__
  EOT

  source {
    eks {
      cluster_arn        = module.eks.cluster_arn
      subnet_ids         = module.vpc.private_subnets
      security_group_ids = [module.eks.node_security_group_id]
    }
  }

  destination {
    amp {
      workspace_arn = aws_prometheus_workspace.this[0].arn
    }
  }

  tags = local.tags

  depends_on = [module.eks]
}

# Mode "kube-prometheus-stack" — DOES consume the chart's ServiceMonitor/
# PodMonitor CRs (via the bundled Prometheus Operator), and gets a local
# Alertmanager. Trade-off vs amp-scraper in one line: managed scraper = less to
# operate; in-cluster stack = ServiceMonitor support + local Alertmanager.
resource "helm_release" "kube_prometheus_stack" {
  count = var.enable_managed_prometheus && var.metrics_mode == "kube-prometheus-stack" ? 1 : 0

  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "65.5.1" # PLACEHOLDER — pin to a tested version
  namespace        = "monitoring"
  create_namespace = true

  set = [
    { name = "prometheus.serviceAccount.create", value = "true" },
    { name = "prometheus.serviceAccount.name", value = local.kube_prometheus_service_account },
    { name = "prometheus.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.kube_prometheus_irsa[0].iam_role_arn },
    { name = "prometheus.prometheusSpec.remoteWrite[0].url", value = "${try(aws_prometheus_workspace.this[0].prometheus_endpoint, "")}api/v1/remote_write" },
    { name = "prometheus.prometheusSpec.remoteWrite[0].sigv4.region", value = var.region },
    { name = "prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues", value = "false" },
    { name = "prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues", value = "false" },
  ]

  depends_on = [module.eks]
}

locals {
  kube_prometheus_service_account = "kube-prometheus-stack-prometheus"
}

# SigV4 remote_write to AMP needs the same IAM permissions AWS documents for the
# managed-collector path (aps:RemoteWrite).
resource "aws_iam_policy" "kube_prometheus_remote_write" {
  count       = var.enable_managed_prometheus && var.metrics_mode == "kube-prometheus-stack" ? 1 : 0
  name        = "${local.name}-amp-remote-write"
  description = "SigV4 remote_write into the AMP workspace for kube-prometheus-stack."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["aps:RemoteWrite", "aps:GetSeries", "aps:GetLabels", "aps:GetMetricMetadata"]
        Resource = aws_prometheus_workspace.this[0].arn
      },
    ]
  })
  tags = local.tags
}

module "kube_prometheus_irsa" {
  count   = var.enable_managed_prometheus && var.metrics_mode == "kube-prometheus-stack" ? 1 : 0
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name = "${local.name}-kube-prometheus"

  role_policy_arns = {
    remote_write = aws_iam_policy.kube_prometheus_remote_write[0].arn
  }

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["monitoring:${local.kube_prometheus_service_account}"]
    }
  }
  tags = local.tags
}

# ── Amazon Managed Grafana ───────────────────────────────────────────────────────
# Off by default: needs IAM Identity Center wiring (an org-level decision, not
# something this module should force), and the workspace bills while idle.
# Point its data source at aws_prometheus_workspace.this once IdC is wired up —
# Grafana's AMP data source needs SigV4 auth against the workspace ARN/endpoint.
resource "aws_grafana_workspace" "this" {
  count = var.enable_managed_grafana ? 1 : 0

  name                     = "${local.name}-grafana"
  account_access_type      = "CURRENT_ACCOUNT"
  authentication_providers = ["AWS_SSO"] # requires IAM Identity Center enabled on the org/account
  permission_type          = "SERVICE_MANAGED"
  data_sources             = ["PROMETHEUS", "CLOUDWATCH"]

  tags = local.tags
}

# ── Log shipping: aws-for-fluent-bit → CloudWatch Logs ───────────────────────────
# This is what makes LOG_STDOUT=1 in the dual-mode chart (dual-mode/utils/logging.q) useful —
# without a shipper the container logs are only as durable as `kubectl logs`.
# Alternative considered: the `amazon-cloudwatch-observability` EKS addon
# (Container Insights) — that bundles its own Fluent Bit config and CloudWatch
# agent, less to hand-wire, but gives up control over per-process log-group
# routing; picking aws-for-fluent-bit here since REQUIREMENTS.md/CONTAINERIZATION
# already name Fluent Bit as the plan of record.
resource "aws_cloudwatch_log_group" "app" {
  count             = var.enable_log_shipping ? 1 : 0
  name              = "/dual-mode/${local.name}/app"
  retention_in_days = var.app_log_retention_days
  kms_key_id        = var.enable_log_encryption ? aws_kms_key.logs[0].arn : null

  tags = merge(local.tags, { Name = "${local.name}-app-logs" })
}

locals {
  fluent_bit_service_account = { namespace = "amazon-cloudwatch", name = "aws-for-fluent-bit" }
}

# No canned Fluent Bit policy in the iam module — build it inline, scoped to the
# two log groups it's allowed to write.
resource "aws_iam_policy" "fluent_bit_logs" {
  count       = var.enable_log_shipping ? 1 : 0
  name        = "${local.name}-fluent-bit-logs"
  description = "Fluent Bit write access to the dual-mode CloudWatch log groups."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogStreams",
          "logs:PutRetentionPolicy",
        ]
        Resource = [
          "${aws_cloudwatch_log_group.eks_cluster.arn}:*",
          "${aws_cloudwatch_log_group.app[0].arn}:*",
        ]
      },
    ]
  })
  tags = local.tags
}

module "fluent_bit_irsa" {
  count   = var.enable_log_shipping ? 1 : 0
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name = "${local.name}-fluent-bit"

  role_policy_arns = {
    logs = aws_iam_policy.fluent_bit_logs[0].arn
  }

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.fluent_bit_service_account.namespace}:${local.fluent_bit_service_account.name}"]
    }
  }
  tags = local.tags
}

resource "helm_release" "aws_for_fluent_bit" {
  count = var.enable_log_shipping ? 1 : 0

  name             = "aws-for-fluent-bit"
  repository       = "https://aws.github.io/eks-charts"
  chart            = "aws-for-fluent-bit"
  version          = "0.1.35" # PLACEHOLDER — pin to a tested version
  namespace        = local.fluent_bit_service_account.namespace
  create_namespace = true

  set = [
    { name = "serviceAccount.create", value = "true" },
    { name = "serviceAccount.name", value = local.fluent_bit_service_account.name },
    { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.fluent_bit_irsa[0].iam_role_arn },
    { name = "cloudWatch.enabled", value = "true" },
    { name = "cloudWatch.region", value = var.region },
    { name = "cloudWatch.logGroupName", value = aws_cloudwatch_log_group.app[0].name },
    { name = "cloudWatch.logStreamPrefix", value = "" },
    { name = "cloudWatch.logRetentionDays", value = tostring(var.app_log_retention_days) },
  ]

  depends_on = [module.eks]
}

# ── GPU metrics: NVIDIA DCGM exporter ────────────────────────────────────────────
# Mirrors helm_release.nvidia_device_plugin's nodeSelector/toleration pattern
# (addons.tf) — same gpu-nim node group. Annotated for the amp-scraper mode
# above (or auto-discovered by kube-prometheus-stack via podMonitorSelector).
resource "helm_release" "dcgm_exporter" {
  count = var.enable_dcgm_exporter ? 1 : 0

  name       = "dcgm-exporter"
  repository = "https://nvidia.github.io/dcgm-exporter/helm-charts"
  chart      = "dcgm-exporter"
  version    = "3.3.9" # PLACEHOLDER — pin to a tested version
  namespace  = "kube-system"

  set = [
    { name = "nodeSelector.workload", value = "gpu-nim" },
    { name = "tolerations[0].key", value = "nvidia.com/gpu" },
    { name = "tolerations[0].operator", value = "Exists" },
    { name = "tolerations[0].effect", value = "NoSchedule" },
    { name = "podAnnotations.prometheus\\.io/scrape", value = "true" },
    { name = "podAnnotations.prometheus\\.io/port", value = "9400" },
    { name = "podAnnotations.prometheus\\.io/path", value = "/metrics" },
  ]

  depends_on = [module.eks]
}
