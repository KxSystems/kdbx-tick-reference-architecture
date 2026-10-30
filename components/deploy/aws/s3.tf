# DRAFT — S3 buckets for source data + models (REQUIREMENTS.md §6).
# Referenced by the seed Job's IRSA policy (iam.tf). Bucket names must be
# globally unique — suffixed with the account id.

locals {
  bucket_suffix = "${var.project}-${var.environment}-${local.account_id}"
}

resource "aws_s3_bucket" "source" {
  bucket = "${local.bucket_suffix}-source"
  tags   = merge(local.tags, { Purpose = "content/trade source data" })
}

resource "aws_s3_bucket" "models" {
  bucket = "${local.bucket_suffix}-models"
  tags   = merge(local.tags, { Purpose = "HF embedding model cache" })
}

resource "aws_s3_bucket_versioning" "source" {
  bucket = aws_s3_bucket.source.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = { source = aws_s3_bucket.source.id, models = aws_s3_bucket.models.id }
  bucket   = each.value

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each = { source = aws_s3_bucket.source.id, models = aws_s3_bucket.models.id }
  bucket   = each.value

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── Lifecycle rules (Phase 4) ─────────────────────────────────────────────────
resource "aws_s3_bucket_lifecycle_configuration" "source" {
  count      = var.enable_s3_lifecycle ? 1 : 0
  bucket     = aws_s3_bucket.source.id
  depends_on = [aws_s3_bucket_versioning.source]

  rule {
    id     = "noncurrent-version-expiry"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.s3_noncurrent_version_expiration_days
    }
  }

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = var.s3_abort_incomplete_multipart_days
    }
  }

  rule {
    id     = "transition-to-ia-glacier"
    status = "Enabled"
    filter {}

    transition {
      days          = var.s3_transition_to_ia_days
      storage_class = "STANDARD_IA"
    }
    transition {
      days          = var.s3_transition_to_glacier_days
      storage_class = "GLACIER"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "models" {
  count  = var.enable_s3_lifecycle ? 1 : 0
  bucket = aws_s3_bucket.models.id

  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = var.s3_abort_incomplete_multipart_days
    }
  }
}
