# DRAFT — Phase 3 TLS plumbing (CONTAINERIZATION.md §11 Phase 3: "TLS everywhere").
#
# House posture (containerization/TODO.md "Hardening" — TLS-at-proxy): HTTPS
# terminates at the edge (ALB/ingress), NOT inside the FastMCP or kdb-x rest-gw
# process code. Nothing here changes that. cert-manager exists in this file for
# two narrower jobs: (a) issuing certs for the OPTIONAL in-mesh q-IPC TLS path
# (TLS_MODE in .env — plaintext today per REQUIREMENTS.md "Not yet in the
# chart"), and (b) ingress certs where ACM is not the answer (e.g. a private
# CA is required for corporate PKI reasons). Do not read this file as adding
# app-level TLS termination.

# ── cert-manager ─────────────────────────────────────────────────────────────
resource "helm_release" "cert_manager" {
  count = var.enable_cert_manager ? 1 : 0

  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = "v1.15.3" # PLACEHOLDER — pin to a tested version
  namespace        = "cert-manager"
  create_namespace = true

  set = [
    { name = "installCRDs", value = "true" },
  ]

  depends_on = [module.eks]
}

resource "aws_acmpca_certificate_authority" "root" {
  count                           = var.enable_private_ca ? 1 : 0
  type                            = "ROOT"
  permanent_deletion_time_in_days = 7

  certificate_authority_configuration {
    key_algorithm     = "RSA_2048"
    signing_algorithm = "SHA256WITHRSA"

    subject {
      common_name         = "${local.name} Root CA"
      organization        = var.project
      organizational_unit = "dual-mode"
    }
  }

  tags = local.tags
}

# A ROOT CA is created in PENDING_CERTIFICATE state — it issues nothing until
# self-signed and activated. This pair does that.
resource "aws_acmpca_certificate" "root" {
  count = var.enable_private_ca ? 1 : 0

  certificate_authority_arn   = aws_acmpca_certificate_authority.root[0].arn
  certificate_signing_request = aws_acmpca_certificate_authority.root[0].certificate_signing_request
  signing_algorithm           = "SHA256WITHRSA"
  template_arn                = "arn:${local.partition}:acm-pca:::template/RootCACertificate/V1"

  validity {
    type  = "YEARS"
    value = var.private_ca_validity_years
  }
}

resource "aws_acmpca_certificate_authority_certificate" "root" {
  count = var.enable_private_ca ? 1 : 0

  certificate_authority_arn = aws_acmpca_certificate_authority.root[0].arn
  certificate               = aws_acmpca_certificate.root[0].certificate
  certificate_chain         = aws_acmpca_certificate.root[0].certificate_chain
}

locals {
  # Either the CA created above, or a BYO corporate CA ARN.
  private_ca_arn = var.enable_private_ca ? aws_acmpca_certificate_authority.root[0].arn : var.private_ca_arn

  aws_privateca_issuer_service_account = { namespace = "cert-manager", name = "aws-privateca-issuer" }
  cluster_issuer_name                  = "${local.name}-aws-pca"
}

# ── aws-privateca-issuer (cert-manager External Issuer for ACM PCA) ─────────────
resource "aws_iam_policy" "aws_privateca_issuer" {
  count       = var.enable_aws_privateca_issuer ? 1 : 0
  name        = "${local.name}-privateca-issuer"
  description = "cert-manager aws-privateca-issuer access to the private CA."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "acm-pca:DescribeCertificateAuthority",
          "acm-pca:GetCertificate",
          "acm-pca:IssueCertificate",
        ]
        Resource = local.private_ca_arn
      },
    ]
  })
  tags = local.tags
}

module "aws_privateca_issuer_irsa" {
  count   = var.enable_aws_privateca_issuer ? 1 : 0
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name = "${local.name}-privateca-issuer"

  role_policy_arns = {
    acm_pca = aws_iam_policy.aws_privateca_issuer[0].arn
  }

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.aws_privateca_issuer_service_account.namespace}:${local.aws_privateca_issuer_service_account.name}"]
    }
  }
  tags = local.tags
}

resource "helm_release" "aws_privateca_issuer" {
  count = var.enable_aws_privateca_issuer ? 1 : 0

  name       = "aws-privateca-issuer"
  repository = "https://cert-manager.github.io/aws-privateca-issuer"
  chart      = "aws-privateca-issuer"
  version    = "1.4.0" # PLACEHOLDER — pin to a tested version
  namespace  = local.aws_privateca_issuer_service_account.namespace

  set = [
    { name = "serviceAccount.create", value = "true" },
    { name = "serviceAccount.name", value = local.aws_privateca_issuer_service_account.name },
    { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = module.aws_privateca_issuer_irsa[0].iam_role_arn },
  ]

  # The issuer chart installs a ClusterIssuer CRD instance that depends on
  # cert-manager's CRDs already existing — sequence after cert_manager.
  depends_on = [module.eks, helm_release.cert_manager]
}

# The actual `ClusterIssuer` object (name = local.cluster_issuer_name, referencing
# local.private_ca_arn) is NOT created here — it's a cert-manager CRD, and
# creating it via the kubernetes provider in the same apply as the CRD install
# is a well-known race (CRD not yet registered when the provider plans). Create
# it with `kubectl apply` once cert-manager + aws-privateca-issuer are up, or in
# a second `terraform apply` once the CRDs exist. Point the Helm chart's
# `tls.issuerName` (values-eks.yaml) at output cert_manager_cluster_issuer_name.
