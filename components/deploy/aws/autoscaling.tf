# DRAFT — Phase 4 autoscaling (CONTAINERIZATION.md §11 Phase 4: "Autoscaling for
# REST_GW and MCP (HPA) and cluster autoscaler for nodes").

# ── metrics-server ──────────────────────────────────────────────────────────────
# Prerequisite for any HPA. Without it, the dual-mode chart's HPAs for `rest-gw`
# and `mcp` (REQUIREMENTS.md: HPA target QP/REST_GW CPU) sit inert — Kubernetes
# has nowhere to read pod CPU/memory from.
resource "helm_release" "metrics_server" {
  count = var.enable_metrics_server ? 1 : 0

  name       = "metrics-server"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = "3.12.2" # PLACEHOLDER — pin to a tested version
  namespace  = "kube-system"

  depends_on = [module.eks]
}

# ── cluster-autoscaler ───────────────────────────────────────────────────────────
# Karpenter alternative: node-shape-aware bin-packing, faster scale-out, no ASG
# min/max to keep in sync with `eks.tf`. Not chosen here because it would
# replace the `default`/`gpu` managed node groups already defined in eks.tf —
# cluster-autoscaler works with those unchanged, so it's the lower-churn default
# for a draft that's meant to extend, not replace, Phase 2.
resource "helm_release" "cluster_autoscaler" {
  count = var.enable_cluster_autoscaler ? 1 : 0

  name       = "cluster-autoscaler"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = "9.43.2" # PLACEHOLDER — pin to a tested version
  namespace  = "kube-system"

  set = [
    { name = "autoDiscovery.clusterName", value = module.eks.cluster_name },
    { name = "awsRegion", value = var.region },
    { name = "rbac.serviceAccount.create", value = "true" },
    { name = "rbac.serviceAccount.name", value = local.cluster_autoscaler_service_account },
    { name = "rbac.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.cluster_autoscaler_irsa[0].iam_role_arn },
  ]

  depends_on = [module.eks]
}

locals {
  cluster_autoscaler_service_account = "cluster-autoscaler"
}

module "cluster_autoscaler_irsa" {
  count   = var.enable_cluster_autoscaler ? 1 : 0
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name                        = "${local.name}-cluster-autoscaler"
  attach_cluster_autoscaler_policy = true
  cluster_autoscaler_cluster_names = [module.eks.cluster_name]

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:${local.cluster_autoscaler_service_account}"]
    }
  }
  tags = local.tags
}

# HARD CONSTRAINT (CONTAINERIZATION.md §8): the query triplet (QP + its paired
# RDB/HDB) must never be HPA-driven. Scaling a QP without its paired RDB/HDB
# breaks the 1:1 triplet contract — capacity for the triplet stays a deliberate
# operator action (`dual-mode/scripts/scale.sh up/down/to`), not something cluster
# resources trigger. Nothing in this file (or the chart's HPAs) targets the
# triplet StatefulSets.
