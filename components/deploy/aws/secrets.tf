# DRAFT — kdb-x licence in Secrets Manager (REQUIREMENTS.md §5).
# The value here is a PLACEHOLDER; the real k4.lic (base64) is uploaded out of
# band (CI, or `aws secretsmanager put-secret-value`) — never commit it.
# External Secrets Operator (addons.tf) syncs this into the k8s Secret
# `dual-mode-license` (key k4.lic) that every pod mounts.

resource "aws_secretsmanager_secret" "kdb_license" {
  name        = var.kdb_license_secret_name
  description = "kdb-x k4.lic for dual-mode (base64-encoded)."
  tags        = local.tags
}

# Seed with a placeholder so `terraform apply` is self-contained; overwrite with
# the real licence afterwards. `ignore_changes` stops TF clobbering it later.
resource "aws_secretsmanager_secret_version" "kdb_license" {
  secret_id     = aws_secretsmanager_secret.kdb_license.id
  secret_string = jsonencode({ "k4.lic" = "REPLACE_WITH_BASE64_ENCODED_LICENCE" })

  lifecycle {
    ignore_changes = [secret_string]
  }
}
