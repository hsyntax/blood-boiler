terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
  backend "s3" {
    key          = "boiler-hosted/control.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}

variable "region" {
  type = string
}

variable "name" {
  type    = string
  default = "boiler-hosted"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,35}$", var.name))
    error_message = "Choose a unique stack name."
  }
}

variable "from_email" {
  type        = string
  description = "Verified SES sender address in this region."
}

variable "ses_configuration_set" {
  type        = string
  description = "Default configuration set on the SES sender identity, if any."
  default     = ""
  validation {
    condition     = can(regex("^[A-Za-z0-9_-]{0,64}$", var.ses_configuration_set))
    error_message = "Use the name of a single SES configuration set or leave it empty."
  }
}

variable "control_image_digest" {
  description = "Immutable digest of the hosted Blood runtime in the control repository."
  type        = string
  default     = ""
  validation {
    condition     = var.control_image_digest == "" || can(regex("^sha256:[a-f0-9]{64}$", var.control_image_digest))
    error_message = "Use a sha256 image digest."
  }
}

resource "aws_ecr_repository" "control" {
  name                 = "${var.name}-control"
  image_tag_mutability = "IMMUTABLE"
}

output "control_repository_url" {
  value = aws_ecr_repository.control.repository_url
}

provider "aws" {
  region = var.region
}
data "aws_caller_identity" "host" {}

resource "aws_dynamodb_table" "auth" {
  name         = "${var.name}-auth"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"
  attribute {
    name = "id"
    type = "S"
  }
  ttl {
    attribute_name = "expires"
    enabled        = true
  }
  point_in_time_recovery { enabled = true }
  lifecycle { prevent_destroy = true }
}

resource "aws_kms_key" "verification" {
  customer_master_key_spec = "HMAC_256"
  key_usage                = "GENERATE_VERIFY_MAC"
}

locals {
  account = data.aws_caller_identity.host.account_id
  ses_arn = "arn:aws:ses:${var.region}:${local.account}"
  # SES also authorizes the identity's default configuration set on SendEmail.
  ses_resources = concat(
    ["${local.ses_arn}:identity/*"],
    var.ses_configuration_set == "" ? [] : ["${local.ses_arn}:configuration-set/${var.ses_configuration_set}"]
  )
  role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  parameters = {
    TABLE      = aws_dynamodb_table.auth.name
    PREFIX     = var.name
    FROM_EMAIL = var.from_email
    OTP_KEY    = aws_kms_key.verification.arn
  }
}

resource "aws_iam_role" "service" {
  for_each           = toset(["api"])
  name               = "${var.name}-${each.key}"
  assume_role_policy = local.role_policy
}

resource "aws_cloudwatch_log_group" "logs" {
  for_each          = toset(["api"])
  name              = "/aws/lambda/${var.name}-${each.key}"
  retention_in_days = 7
}

resource "aws_iam_role_policy" "api" {
  role = aws_iam_role.service["api"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.logs["api"].arn}:*" },
      { Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:ConditionCheckItem"], Resource = aws_dynamodb_table.auth.arn },
      { Effect = "Allow", Action = "kms:GenerateMac", Resource = aws_kms_key.verification.arn },
      { Effect = "Allow", Action = "ses:SendEmail", Resource = local.ses_resources, Condition = { StringEquals = { "ses:FromAddress" = var.from_email } } },
    ]
  })
}

resource "aws_lambda_function" "api" {
  function_name = "${var.name}-api"
  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.control.repository_url}@${var.control_image_digest}"
  architectures = ["x86_64"]
  role          = aws_iam_role.service["api"].arn
  lifecycle {
    precondition {
      condition     = var.control_image_digest != ""
      error_message = "Bootstrap the control ECR repository and push the Blood runtime first."
    }
  }
  timeout     = 85
  memory_size = 512
  publish     = true
  environment { variables = local.parameters }
  depends_on = [aws_iam_role_policy.api]
}
