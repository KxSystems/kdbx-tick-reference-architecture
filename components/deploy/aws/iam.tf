
module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name             = "${local.name}-ebs-csi"
  attach_ebs_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }
  tags = local.tags
}

module "efs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name             = "${local.name}-efs-csi"
  attach_efs_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.service_accounts.efs_csi.namespace}:${local.service_accounts.efs_csi.name}"]
    }
  }
  tags = local.tags
}

module "fsx_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name                    = "${local.name}-fsx-csi"
  attach_fsx_lustre_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.service_accounts.fsx_csi.namespace}:${local.service_accounts.fsx_csi.name}"]
    }
  }
  tags = local.tags
}

module "lb_controller_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name                              = "${local.name}-aws-lb-controller"
  attach_load_balancer_controller_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.service_accounts.aws_lb_controller.namespace}:${local.service_accounts.aws_lb_controller.name}"]
    }
  }
  tags = local.tags
}

# External Secrets Operator — read the kdb-x licence (and any future app secrets)
# from Secrets Manager (REQUIREMENTS.md §5).
module "external_secrets_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name                      = "${local.name}-external-secrets"
  attach_external_secrets_policy = true

  external_secrets_secrets_manager_arns = [
    aws_secretsmanager_secret.kdb_license.arn,
    "arn:${local.partition}:secretsmanager:${var.region}:${local.account_id}:secret:${var.project}/*",
  ]

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.service_accounts.external_secrets.namespace}:${local.service_accounts.external_secrets.name}"]
    }
  }
  tags = local.tags
}

# Data-seed job — reads source data + models from S3 into the hdb / hf-cache PVCs
# (REQUIREMENTS.md §Data seeding).
resource "aws_iam_policy" "data_seed_s3_read" {
  name        = "${local.name}-data-seed-s3-read"
  description = "Read-only access to the dual-mode source + models buckets for the seed job."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ListBuckets"
        Effect = "Allow"
        Action = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = [
          aws_s3_bucket.source.arn,
          aws_s3_bucket.models.arn,
        ]
      },
      {
        Sid    = "GetObjects"
        Effect = "Allow"
        Action = ["s3:GetObject"]
        Resource = [
          "${aws_s3_bucket.source.arn}/*",
          "${aws_s3_bucket.models.arn}/*",
        ]
      },
    ]
  })
  tags = local.tags
}

module "data_seed_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.44"

  role_name = "${local.name}-data-seed"

  role_policy_arns = {
    s3_read = aws_iam_policy.data_seed_s3_read.arn
  }

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["${local.service_accounts.data_seed.namespace}:${local.service_accounts.data_seed.name}"]
    }
  }
  tags = local.tags
}
