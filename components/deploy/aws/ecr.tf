# ECR repositories — one per image the deploy component builds (components/deploy/docker/
# *.Dockerfile) and the Helm chart pulls (values-eks.yaml image.repository / cuvs.image /
# ingest.image / enrichJob.image / mcpImage). The list is var.ecr_images; the output
# ecr_repository_urls maps each name to its URL.

resource "aws_ecr_repository" "this" {
  for_each = toset(var.ecr_images)

  name                 = each.value
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = local.tags
}

# Keep the last 20 images; expire untagged after 7 days. PLACEHOLDER policy.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep only the most recent 20 tagged images"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["v", "1", "2"]
          countType     = "imageCountMoreThan"
          countNumber   = 20
        }
        action = { type = "expire" }
      },
    ]
  })
}
