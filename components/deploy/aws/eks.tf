# DRAFT — EKS cluster + managed node group + core addons.
# Uses the community EKS module. IRSA is enabled so the CSI drivers / LB
# controller / External Secrets can assume scoped IAM roles (see iam.tf).

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.24"

  cluster_name    = local.name
  cluster_version = var.cluster_version

  cluster_endpoint_public_access  = var.cluster_endpoint_public_access
  cluster_endpoint_private_access = true

  enable_irsa = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Control-plane logs → the Terraform-owned log group in observability.tf, so
  # retention + KMS are enforceable (the module's own log group has neither).
  cluster_enabled_log_types   = var.cluster_enabled_log_types
  create_cloudwatch_log_group = false

  # Secrets envelope encryption. `cluster_encryption_config = null` skips it;
  # the module provisions its own KMS key when non-null (no BYO key here — add
  # `provider_key_arn` if the account mandates a specific CMK).
  cluster_encryption_config = var.enable_eks_secrets_encryption ? { resources = ["secrets"] } : null

  # Managed core addons. EBS CSI is the default StorageClass backing node-local
  # PVCs; EFS/FSx CSI are installed as helm releases in addons.tf so we can pin
  # the IRSA role. coredns/kube-proxy/vpc-cni are cluster-critical.
  cluster_addons = {
    coredns    = { most_recent = true }
    kube-proxy = { most_recent = true }
    vpc-cni    = { most_recent = true }
    aws-ebs-csi-driver = {
      most_recent              = true
      service_account_role_arn = module.ebs_csi_irsa.iam_role_arn
    }
  }

  eks_managed_node_group_defaults = {
    ami_type       = "AL2_x86_64"
    disk_size      = var.node_disk_size
    instance_types = var.node_instance_types
  }

  eks_managed_node_groups = {
    default = {
      min_size     = var.node_group_min_size
      max_size     = var.node_group_max_size
      desired_size = var.node_group_desired_size

      instance_types = var.node_instance_types
      capacity_type  = "ON_DEMAND"

      labels = {
        workload = "dual-mode"
      }

      # Node role needs ECR pull (see REQUIREMENTS.md §2).
      iam_role_additional_policies = {
        ecr_readonly = "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
        ssm          = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      # Cluster-autoscaler ASG discovery tags (autoscaling.tf) — without both,
      # the autoscaler can't find this ASG and fails silently (no error, no
      # scaling).
      tags = merge(local.tags, {
        "k8s.io/cluster-autoscaler/enabled"       = "true"
        "k8s.io/cluster-autoscaler/${local.name}" = "owned"
      })
    }

    # DRAFT — GPU capacity for the EXTERNAL NVIDIA nv-ingest + embedding NIM
    # pods (their own AIQ-owned Helm charts — NOT vendored in this repo). The
    # dual-mode INGEST process itself is CPU-only (tokenizer, no GPU) and stays on
    # the `default` group. Scales from zero (desired 0) so GPUs cost nothing
    # until the NIM charts request them; the taint keeps non-GPU pods off.
    gpu = {
      min_size     = var.gpu_node_group_min_size
      max_size     = var.gpu_node_group_max_size
      desired_size = var.gpu_node_group_desired_size

      ami_type       = "AL2_x86_64_GPU"
      instance_types = var.gpu_node_instance_types
      capacity_type  = "ON_DEMAND"

      labels = {
        workload = "gpu-nim"
      }

      taints = {
        nvidia_gpu = {
          key    = "nvidia.com/gpu"
          value  = "true"
          effect = "NO_SCHEDULE"
        }
      }

      iam_role_additional_policies = {
        ecr_readonly = "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
        ssm          = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      tags = merge(local.tags, {
        "k8s.io/cluster-autoscaler/enabled"       = "true"
        "k8s.io/cluster-autoscaler/${local.name}" = "owned"
      })
    }
  }

  # DRAFT: grant the operator/CI principal cluster-admin. Replace with the
  # bank's actual access-entry mapping (SSO roles, platform admins, etc.).
  enable_cluster_creator_admin_permissions = true

  tags = local.tags

  depends_on = [aws_cloudwatch_log_group.eks_cluster]
}
