# DRAFT — cluster addons installed via Helm. Each wires its service account to
# the matching IRSA role from iam.tf. These are the "platform-owned" pieces the
# dual-mode chart assumes exist (REQUIREMENTS.md §3/§4/§5).

# ── AWS Load Balancer Controller (ingress.className=alb) ───────────────────────
resource "helm_release" "aws_lb_controller" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "1.8.1" # PLACEHOLDER — pin to a tested version
  namespace  = "kube-system"

  set = [
    { name = "clusterName", value = module.eks.cluster_name },
    { name = "serviceAccount.create", value = "true" },
    { name = "serviceAccount.name", value = local.service_accounts.aws_lb_controller.name },
    { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.lb_controller_irsa.iam_role_arn },
    { name = "region", value = var.region },
    { name = "vpcId", value = module.vpc.vpc_id },
  ]

  depends_on = [module.eks]
}

# ── EFS CSI driver (efs-sc) ────────────────────────────────────────────────────
resource "helm_release" "efs_csi_driver" {
  name       = "aws-efs-csi-driver"
  repository = "https://kubernetes-sigs.github.io/aws-efs-csi-driver/"
  chart      = "aws-efs-csi-driver"
  version    = "3.0.6" # PLACEHOLDER
  namespace  = "kube-system"

  set = [
    { name = "controller.serviceAccount.create", value = "true" },
    { name = "controller.serviceAccount.name", value = local.service_accounts.efs_csi.name },
    { name = "controller.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.efs_csi_irsa.iam_role_arn },
  ]

  depends_on = [module.eks]
}

# ── FSx for Lustre CSI driver (fsx-sc) ─────────────────────────────────────────
resource "helm_release" "fsx_csi_driver" {
  name       = "aws-fsx-csi-driver"
  repository = "https://kubernetes-sigs.github.io/aws-fsx-csi-driver/"
  chart      = "aws-fsx-csi-driver"
  version    = "1.9.0" # PLACEHOLDER
  namespace  = "kube-system"

  set = [
    { name = "controller.serviceAccount.create", value = "true" },
    { name = "controller.serviceAccount.name", value = local.service_accounts.fsx_csi.name },
    { name = "controller.serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.fsx_csi_irsa.iam_role_arn },
  ]

  depends_on = [module.eks]
}

# ── External Secrets Operator (syncs the kdb licence from Secrets Manager) ─────
resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = "0.10.4" # PLACEHOLDER
  namespace        = local.service_accounts.external_secrets.namespace
  create_namespace = true

  set = [
    { name = "installCRDs", value = "true" },
    { name = "serviceAccount.name", value = local.service_accounts.external_secrets.name },
    { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.external_secrets_irsa.iam_role_arn },
  ]

  depends_on = [module.eks]
}

# ── NVIDIA device plugin (makes GPUs schedulable on the `gpu` node group) ──────
# DRAFT — advertises nvidia.com/gpu on the GPU nodes so the EXTERNAL nv-ingest +
# embedding NIM pods (AIQ-owned charts, not vendored here) can request GPUs. The
# DaemonSet is pinned to the gpu node group (workload=gpu-nim) and tolerates its
# nvidia.com/gpu taint. AL2_x86_64_GPU AMIs already ship the NVIDIA driver.
resource "helm_release" "nvidia_device_plugin" {
  name       = "nvidia-device-plugin"
  repository = "https://nvidia.github.io/k8s-device-plugin"
  chart      = "nvidia-device-plugin"
  version    = "0.16.2" # PLACEHOLDER — pin to a tested version
  namespace  = "kube-system"

  set = [
    { name = "nodeSelector.workload", value = "gpu-nim" },
    { name = "tolerations[0].key", value = "nvidia.com/gpu" },
    { name = "tolerations[0].operator", value = "Exists" },
    { name = "tolerations[0].effect", value = "NoSchedule" },
  ]

  depends_on = [module.eks]
}

# ── Route53 private zone for the ALB hostnames (values-eks: *.dual-mode.internal) ──
resource "aws_route53_zone" "private" {
  count = var.create_route53_zone ? 1 : 0
  name  = var.route53_zone_name

  vpc {
    vpc_id = module.vpc.vpc_id
  }
  tags = local.tags
}
