resource "aws_dynamodb_table" "controller" {
  name         = var.name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"
  attribute {
    name = "id"
    type = "S"
  }
}

resource "aws_s3_bucket" "builder" {
  bucket_prefix = "${var.name}-"
}

resource "aws_s3_bucket_public_access_block" "builder" {
  bucket                  = aws_s3_bucket.builder.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "builder" {
  bucket = aws_s3_bucket.builder.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "builder" {
  bucket = aws_s3_bucket.builder.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.builder.arn, "${aws_s3_bucket.builder.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.builder]
}

resource "aws_s3_bucket_lifecycle_configuration" "builder" {
  bucket = aws_s3_bucket.builder.id
  rule {
    id     = "expire-cache"
    status = "Enabled"
    filter { prefix = "cache/" }
    expiration { days = 30 }
  }
  dynamic "rule" {
    for_each = var.hosted ? [1] : []
    content {
      id     = "expire-host-proofs"
      status = "Enabled"
      filter { prefix = "enroll/" }
      expiration { days = 1 }
    }
  }
  rule {
    id     = "abort-incomplete"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload { days_after_initiation = 1 }
  }
}

locals {
  artifact_files = merge({ for filename in ["worker", "cache", "toolchain.tar.zst"] :
    filename => "${var.dist}/${filename}"
    }, var.hosted ? {
    "enroll.py"  = "${path.module}/../hosted/worker/enroll.py"
    "command.py" = "${path.module}/../hosted/worker/command.py"
  } : {})
  artifacts = { for filename, path in local.artifact_files : filename => filesha256(path) }
}

resource "aws_s3_object" "artifact" {
  for_each    = local.artifacts
  bucket      = aws_s3_bucket.builder.id
  key         = "artifacts/${each.value}/${each.key}"
  source      = local.artifact_files[each.key]
  source_hash = each.value
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_ecr_repository" "controller" {
  name                 = var.name
  image_tag_mutability = "IMMUTABLE"
}
