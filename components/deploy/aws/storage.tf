# DRAFT — RWX storage backends (REQUIREMENTS.md §3):
#   - EFS  → tplogs (small, append + replay)  → StorageClass efs-sc
#   - FSx for Lustre → hdb (random-read heavy) → StorageClass fsx-sc
# The MCP HF model cache (values-eks: mcp.hfCache.storageClassName=efs-sc) also
# rides the EFS StorageClass.

# ── Security groups ────────────────────────────────────────────────────────────
resource "aws_security_group" "efs" {
  name        = "${local.name}-efs"
  description = "NFS from EKS nodes to EFS"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description     = "NFS from cluster"
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = local.tags
}

resource "aws_security_group" "fsx" {
  name        = "${local.name}-fsx"
  description = "Lustre from EKS nodes to FSx"
  vpc_id      = module.vpc.vpc_id

  # Lustre traffic (988 + 1018-1023) from the cluster nodes.
  ingress {
    description     = "Lustre from cluster"
    from_port       = 988
    to_port         = 988
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
  ingress {
    description     = "Lustre ephemeral from cluster"
    from_port       = 1018
    to_port         = 1023
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
  # Lustre nodes also talk to each other on the same ports.
  ingress {
    description = "Lustre intra-fs"
    from_port   = 988
    to_port     = 1023
    protocol    = "tcp"
    self        = true
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = local.tags
}

# ── EFS filesystem + mount targets (one per private subnet) ─────────────────────
resource "aws_efs_file_system" "tplogs" {
  creation_token = "${local.name}-tplogs"
  encrypted      = true

  # Bursting is fine for tplog append/replay. Switch to provisioned if EOD
  # replay throughput becomes a bottleneck.
  throughput_mode = "bursting"

  tags = merge(local.tags, { Name = "${local.name}-tplogs" })
}

resource "aws_efs_mount_target" "tplogs" {
  count           = var.az_count
  file_system_id  = aws_efs_file_system.tplogs.id
  subnet_id       = module.vpc.private_subnets[count.index]
  security_groups = [aws_security_group.efs.id]
}

# EFS's own automatic daily backups (separate AWS-managed vault, distinct from
# the custom vault/plan in backup.tf which also selects this filesystem by ARN
# — belt-and-suspenders; drop one if the duplication is unwanted). Cheap and
# obviously correct, so on by default.
resource "aws_efs_backup_policy" "tplogs" {
  count          = var.enable_efs_backup ? 1 : 0
  file_system_id = aws_efs_file_system.tplogs.id

  backup_policy {
    status = "ENABLED"
  }
}

# ── FSx for Lustre filesystem (HDB) ─────────────────────────────────────────────
# Single-AZ reality: subnet_ids is deliberately one subnet (below), not a list
# — FSx for Lustre has no multi-AZ mode, so an AZ loss takes the HDB filesystem
# with it. This is NOT fixable by passing a subnet list. The options on an AZ
# loss are: restore from an AWS Backup recovery point (backup.tf) into a new
# filesystem, or rebuild from source via an S3 data-repository association (not
# configured today — see the comment below). There is no "make it multi-AZ".
resource "aws_fsx_lustre_file_system" "hdb" {
  storage_capacity            = var.fsx_storage_capacity
  subnet_ids                  = [module.vpc.private_subnets[0]]
  security_group_ids          = [aws_security_group.fsx.id]
  deployment_type             = var.fsx_deployment_type
  per_unit_storage_throughput = var.fsx_per_unit_throughput

  # Native automatic backups — independent of, and simpler than, the AWS Backup
  # plan in backup.tf (which also covers this filesystem). Requires a
  # PERSISTENT deployment type (see backup.tf's DRA/SCRATCH caveats).
  automatic_backup_retention_days   = var.fsx_automatic_backup_retention_days
  daily_automatic_backup_start_time = var.fsx_daily_backup_start_time

  # DRAFT: optionally hydrate HDB partitions directly from S3 by attaching a
  # data repository association to aws_s3_bucket.source. Left off in the draft;
  # the seed Job (data_seed IRSA) covers population instead. NOTE: a DRA is
  # incompatible with AWS Backup on this filesystem (backup.tf) — keep that in
  # mind before ever turning this on.

  tags = merge(local.tags, { Name = "${local.name}-hdb" })
}

# ── StorageClasses (names must match values-eks.yaml) ───────────────────────────
# NOTE: these depend on the EFS/FSx CSI drivers being installed (addons.tf).
resource "kubernetes_storage_class_v1" "efs_sc" {
  metadata {
    name = "efs-sc"
  }
  storage_provisioner = "efs.csi.aws.com"
  reclaim_policy      = "Retain"

  parameters = {
    provisioningMode = "efs-ap" # dynamic access-point per PVC
    fileSystemId     = aws_efs_file_system.tplogs.id
    directoryPerms   = "0775"
    uid              = "1000" # the image's kx user (see manifest securityContext)
    gid              = "1000"
  }

  depends_on = [helm_release.efs_csi_driver]
}

resource "kubernetes_storage_class_v1" "fsx_sc" {
  metadata {
    name = "fsx-sc"
  }
  storage_provisioner = "fsx.csi.aws.com"
  reclaim_policy      = "Retain"

  parameters = {
    subnetId         = module.vpc.private_subnets[0]
    securityGroupIds = aws_security_group.fsx.id
    deploymentType   = var.fsx_deployment_type
  }

  depends_on = [helm_release.fsx_csi_driver]
}

# gp3 — the aws-ebs-csi-driver addon (eks.tf) is installed but the module
# provisions no StorageClass of its own, so any plain ReadWriteOnce PVC (no
# storageClassName set) silently lands on the legacy in-tree `gp2` default.
# This gives node-local PVCs an explicit, encrypted, modern-volume-type class.
resource "kubernetes_storage_class_v1" "gp3_sc" {
  count = var.enable_gp3_storage_class ? 1 : 0

  metadata {
    name = "gp3"
    annotations = var.gp3_storage_class_is_default ? {
      "storageclass.kubernetes.io/is-default-class" = "true"
    } : {}
  }
  storage_provisioner = "ebs.csi.aws.com"
  reclaim_policy      = "Delete"
  volume_binding_mode = "WaitForFirstConsumer"

  parameters = {
    type      = "gp3"
    encrypted = "true"
  }

  # NOTE: this does NOT unset the existing in-tree `gp2` StorageClass's
  # is-default-class annotation — Terraform didn't create that object, so
  # taking it over here would mean importing a resource this config doesn't
  # own. If var.gp3_storage_class_is_default = true, remove gp2's default
  # annotation by hand (`kubectl patch storageclass gp2 -p ...`) or the
  # cluster will have two "default" StorageClasses, which Kubernetes resolves
  # by picking whichever was created most recently — not something to rely on.
  depends_on = [module.eks]
}
