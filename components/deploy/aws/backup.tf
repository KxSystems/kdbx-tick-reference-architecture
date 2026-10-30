# DRAFT — Phase 4 backup/restore (CONTAINERIZATION.md §11 Phase 4: "Backup/restore
# drill on FSx/EFS for HDB partitions"). Cheap relative to the CA/Grafana items —
# on by default (var.enable_backup = true).

resource "aws_kms_key" "backup" {
  count               = var.enable_backup ? 1 : 0
  description         = "${local.name} AWS Backup vault encryption"
  enable_key_rotation = true
  tags                = local.tags
}

resource "aws_kms_alias" "backup" {
  count         = var.enable_backup ? 1 : 0
  name          = "alias/${local.name}-backup"
  target_key_id = aws_kms_key.backup[0].key_id
}

resource "aws_backup_vault" "this" {
  count       = var.enable_backup ? 1 : 0
  name        = "${local.name}-backup"
  kms_key_arn = aws_kms_key.backup[0].arn
  tags        = local.tags
}

resource "aws_iam_role" "backup" {
  count = var.enable_backup ? 1 : 0
  name  = "${local.name}-backup"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "backup.amazonaws.com" }
        Action    = "sts:AssumeRole"
      },
    ]
  })
  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "backup" {
  count      = var.enable_backup ? 1 : 0
  role       = aws_iam_role.backup[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup"
}

resource "aws_iam_role_policy_attachment" "restore" {
  count      = var.enable_backup ? 1 : 0
  role       = aws_iam_role.backup[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores"
}

# NOTE: AWS Backup does not support cold-storage transition for every resource
# type (FSx is one of the exceptions as of this writing). Both filesystems sit
# in the same plan here per the spec, but if a real account rejects
# `cold_storage_after` on the FSx recovery points, split into a per-resource-type
# plan/rule (EFS with cold storage, FSx without) rather than dropping cold
# storage for both. Verify against the current AWS Backup resource-type support
# matrix before enabling in a real account.
resource "aws_backup_plan" "this" {
  count = var.enable_backup ? 1 : 0
  name  = "${local.name}-backup-plan"

  rule {
    rule_name         = "daily"
    target_vault_name = aws_backup_vault.this[0].name
    schedule          = var.backup_daily_schedule

    lifecycle {
      cold_storage_after = var.backup_daily_cold_storage_after_days
      delete_after       = var.backup_daily_delete_after_days
    }
  }

  rule {
    rule_name         = "weekly"
    target_vault_name = aws_backup_vault.this[0].name
    schedule          = var.backup_weekly_schedule

    lifecycle {
      cold_storage_after = var.backup_weekly_cold_storage_after_days
      delete_after       = var.backup_weekly_delete_after_days
    }
  }

  tags = local.tags
}

# Select by resource ARN, not tags — a mistagged filesystem would silently fall
# out of a tag-matching selection; ARNs are exact.
resource "aws_backup_selection" "this" {
  count        = var.enable_backup ? 1 : 0
  name         = "${local.name}-backup-selection"
  iam_role_arn = aws_iam_role.backup[0].arn
  plan_id      = aws_backup_plan.this[0].id

  resources = [
    aws_efs_file_system.tplogs.arn,
    aws_fsx_lustre_file_system.hdb.arn,
  ]
}

# Two real constraints on ever changing storage.tf's FSx config:
#   1. FSx for Lustre backups require a PERSISTENT deployment type — the
#      current PERSISTENT_2 (storage.tf) qualifies; SCRATCH_* would not.
#   2. FSx backups are unsupported on a file system with a data-repository
#      association (DRA). storage.tf deliberately leaves the DRA off today
#      (the seed Job populates HDB instead) — this backup selection depends on
#      that staying true. Enabling a DRA later would break this selection for
#      the hdb filesystem.
