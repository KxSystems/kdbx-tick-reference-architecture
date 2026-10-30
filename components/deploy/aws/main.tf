# DRAFT — shared locals and data sources.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  name = "${var.project}-${var.environment}"

  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # Kubernetes namespace/service-account names consumed by IRSA trust policies.
  # These must match what the Helm chart / addon charts actually use.
  service_accounts = {
    aws_lb_controller = { namespace = "kube-system", name = "aws-load-balancer-controller" }
    efs_csi           = { namespace = "kube-system", name = "efs-csi-controller-sa" }
    fsx_csi           = { namespace = "kube-system", name = "fsx-csi-controller-sa" }
    external_secrets  = { namespace = "external-secrets", name = "external-secrets" }
    data_seed         = { namespace = var.namespace, name = "dual-mode-data-seed" }
  }

  tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
      Component   = "dual-mode-eks"
    },
    var.tags,
  )
}
