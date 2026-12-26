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

variable "hourly_usd_micros" {
  type    = number
  default = 0
  validation {
    condition     = var.hourly_usd_micros >= 0 && floor(var.hourly_usd_micros) == var.hourly_usd_micros
    error_message = "Specify a nonnegative integer hourly rate in microdollars."
  }
}

variable "quota_seconds" {
  description = "Lifetime metered seconds per account. Zero disables this soft quota."
  type        = number
  default     = 36000
  validation {
    condition     = var.quota_seconds >= 0 && floor(var.quota_seconds) == var.quota_seconds
    error_message = "Use a nonnegative whole number of seconds."
  }
}

variable "tenants" {
  description = "Map by project of tenant outputs from isolated hosted stacks, in the same account and region."
  type = map(object({
    project        = string
    region         = string
    worker_role    = string
    worker_role_id = string
    controller     = string
    group          = string
    template       = string
    bucket         = string
  }))
  validation {
    condition = length(var.tenants) > 0 && alltrue([for k, t in var.tenants :
      k == t.project && k == t.controller && can(regex("^[a-z][a-z0-9-]{2,35}$", k)) &&
      t.region == var.region && !contains(["${var.name}-api", "${var.name}-sign", "${var.name}-sweep"], k)
      ]) && alltrue([for field in ["bucket", "template", "group", "worker_role_id", "worker_role"] :
    length(distinct([for t in var.tenants : t[field]])) == length(var.tenants)])
    error_message = "Provide distinct tenant stacks keyed by their project names, all in the control region."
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
  # Only pending or retired secrets are indexed. These records have no TTL.
  attribute {
    name = "cleanup"
    type = "S"
  }
  attribute {
    name = "due"
    type = "N"
  }
  global_secondary_index {
    name            = "cleanup"
    projection_type = "KEYS_ONLY"
    key_schema {
      attribute_name = "cleanup"
      key_type       = "HASH"
    }
    key_schema {
      attribute_name = "due"
      key_type       = "RANGE"
    }
  }
  ttl {
    attribute_name = "expires"
    enabled        = true
  }
  point_in_time_recovery { enabled = true }
  lifecycle { prevent_destroy = true }
}

resource "aws_dynamodb_table_item" "pool" {
  table_name = aws_dynamodb_table.auth.name
  hash_key   = "id"
  item       = jsonencode({ id = { S = "pool" }, config = { S = jsonencode(var.tenants) } })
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
  secrets     = "arn:aws:secretsmanager:${var.region}:${local.account}:secret:${var.name}"
  role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  parameters = {
    TABLE      = aws_dynamodb_table.auth.name
    PRICE      = tostring(var.hourly_usd_micros)
    QUOTA      = tostring(var.quota_seconds)
    PREFIX     = var.name
    FROM_EMAIL = var.from_email
    OTP_KEY    = aws_kms_key.verification.arn
    SIGNER     = aws_lambda_function.sign.function_name
  }
}

resource "aws_iam_role" "service" {
  for_each           = toset(["api", "sign"])
  name               = "${var.name}-${each.key}"
  assume_role_policy = local.role_policy
}

resource "aws_cloudwatch_log_group" "logs" {
  for_each          = toset(["api", "sign", "sweep"])
  name              = "/aws/lambda/${var.name}-${each.key}"
  retention_in_days = 7
}

resource "aws_iam_role_policy" "sign" {
  role = aws_iam_role.service["sign"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue", "secretsmanager:CreateSecret"], Resource = "${local.secrets}/ca/*" },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.logs["sign"].arn}:*" }
    ]
  })
}

resource "aws_iam_role_policy" "api" {
  role = aws_iam_role.service["api"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = [for key in ["api", "sweep"] : "${aws_cloudwatch_log_group.logs[key].arn}:*"] },
      { Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:ConditionCheckItem"], Resource = aws_dynamodb_table.auth.arn },
      { Effect = "Allow", Action = "dynamodb:Query", Resource = "${aws_dynamodb_table.auth.arn}/index/cleanup" },
      { Effect = "Allow", Action = "kms:GenerateMac", Resource = aws_kms_key.verification.arn },
      { Effect = "Allow", Action = "ses:SendEmail", Resource = local.ses_resources, Condition = { StringEquals = { "ses:FromAddress" = var.from_email } } },
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue", "secretsmanager:CreateSecret", "secretsmanager:DeleteSecret"], Resource = "${local.secrets}/tailnet/*" },
      { Effect = "Allow", Action = "s3:GetObject", Resource = [for t in var.tenants : "arn:aws:s3:::${t.bucket}/enroll/${t.worker_role_id}:*/host"] },
      { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = concat([aws_lambda_function.sign.arn], [for t in var.tenants : "arn:aws:lambda:${var.region}:${local.account}:function:${t.controller}"]) },
      { Effect = "Allow", Action = ["ec2:DescribeInstances", "ec2:DescribeSecurityGroups"], Resource = "*", Condition = { StringEquals = { "aws:RequestedRegion" = var.region } } },
      { Effect = "Allow", Action = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress", "ec2:UpdateSecurityGroupRuleDescriptionsIngress"],
      Resource = [for t in var.tenants : "arn:aws:ec2:${var.region}:${local.account}:security-group/${t.group}"] }
    ]
  })
}

resource "aws_lambda_function" "sign" {
  function_name = "${var.name}-sign"
  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.control.repository_url}@${var.control_image_digest}"
  architectures = ["x86_64"]
  role          = aws_iam_role.service["sign"].arn
  image_config {
    entry_point = ["/var/runtime/signer"]
  }
  lifecycle {
    precondition {
      condition     = var.control_image_digest != ""
      error_message = "Bootstrap the control ECR repository and push the Blood runtime first."
    }
  }
  timeout     = 15
  memory_size = 512
  environment { variables = { PREFIX = var.name } }
  depends_on = [aws_iam_role_policy.sign]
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
  depends_on = [aws_iam_role_policy.api, aws_dynamodb_table_item.pool]
}

resource "aws_lambda_alias" "enroll" {
  for_each         = var.tenants
  name             = each.key
  function_name    = aws_lambda_function.api.function_name
  function_version = aws_lambda_function.api.version
}

resource "aws_lambda_function" "sweep" {
  function_name = "${var.name}-sweep"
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
  environment { variables = local.parameters }
  depends_on = [aws_iam_role_policy.api, aws_dynamodb_table_item.pool]
}

resource "aws_cloudwatch_event_rule" "minute" {
  for_each            = var.tenants
  name                = "${substr(var.name, 0, 24)}-${each.key}"
  schedule_expression = "rate(1 minute)"
}

resource "aws_lambda_permission" "sweep" {
  for_each      = var.tenants
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.sweep.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.minute[each.key].arn
}

resource "aws_cloudwatch_event_target" "minute" {
  for_each   = var.tenants
  rule       = aws_cloudwatch_event_rule.minute[each.key].name
  input      = jsonencode({ project = each.key })
  arn        = aws_lambda_function.sweep.arn
  depends_on = [aws_lambda_permission.sweep]
}

# An account can rotate or disconnect before its first worker allocation.
resource "aws_cloudwatch_event_rule" "cleanup" {
  name                = "${var.name}_secret_cleanup"
  schedule_expression = "rate(1 minute)"
}

resource "aws_lambda_permission" "cleanup" {
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.sweep.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.cleanup.arn
}

resource "aws_cloudwatch_event_target" "cleanup" {
  rule       = aws_cloudwatch_event_rule.cleanup.name
  input      = jsonencode({ action = "secrets" })
  arn        = aws_lambda_function.sweep.arn
  depends_on = [aws_lambda_permission.cleanup]
}
