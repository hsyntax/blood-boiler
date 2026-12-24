data "aws_caller_identity" "current" {}
data "aws_iam_outbound_web_identity_federation" "account" {}

locals {
  account      = data.aws_caller_identity.current.account_id
  function_arn = "arn:aws:lambda:${var.region}:${local.account}:function:${var.name}"
  worker_arn   = "arn:aws:ec2:${var.region}:${local.account}:instance/*"
  cache_arn    = "${aws_s3_bucket.builder.arn}/cache/*"
  principals = {
    worker     = "ec2.amazonaws.com"
    controller = "lambda.amazonaws.com"
    tick       = "scheduler.amazonaws.com"
  }
}

resource "aws_iam_role" "service" {
  for_each = local.principals
  name     = "${var.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [merge({
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = each.value }
      }, each.key == "tick" ? {
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account }
        ArnEquals    = { "aws:SourceArn" = "arn:aws:scheduler:${var.region}:${local.account}:schedule-group/default" }
      }
    } : {})]
  })
}

resource "aws_iam_instance_profile" "worker" {
  name = var.name
  role = aws_iam_role.service["worker"].name
}

resource "tailscale_federated_identity" "worker" {
  description = "Blood Boiler"
  issuer      = data.aws_iam_outbound_web_identity_federation.account.issuer_identifier
  subject     = aws_iam_role.service["worker"].arn
  scopes      = ["auth_keys"]
  tags        = ["tag:blood-boiler"]
}

resource "aws_iam_role_policy" "worker" {
  role = aws_iam_role.service["worker"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["sts:GetWebIdentityToken"]
        Resource = "*"
        Condition = {
          "ForAnyValue:StringEquals" = { "sts:IdentityTokenAudience" = tailscale_federated_identity.worker.audience }
          NumericLessThanEquals      = { "sts:DurationSeconds" = "300" }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = local.function_arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.builder.arn}/artifacts/*"
      },
      {
        Effect = "Allow"
        # GetObject misses must return 404 for sccache's startup probe.
        # Only the dedicated builder bucket is listable.
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.builder.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
        Resource = local.cache_arn
      }
    ]
  })
}

resource "aws_iam_role_policy" "controller" {
  role = aws_iam_role.service["controller"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.controller.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem"]
        Resource = aws_dynamodb_table.controller.arn
        Condition = {
          "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["builder"] }
          Null                        = { "dynamodb:LeadingKeys" = "false" }
        }
      },
      {
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = aws_iam_role.service["worker"].arn
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:DescribeInstances"
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
      },
      {
        Effect = "Allow"
        Action = "ec2:RunInstances"
        Resource = concat([
          aws_launch_template.worker.arn, aws_subnet.builder.arn, aws_security_group.worker.arn,
          "arn:aws:ec2:${var.region}::image/${data.aws_ami.ubuntu.id}",
          "arn:aws:ec2:${var.region}:${local.account}:network-interface/*",
          "arn:aws:ec2:${var.region}:${local.account}:volume/*"
        ], [for subnet in aws_subnet.fallback : subnet.arn])
      },
      {
        Effect   = "Allow"
        Action   = "ec2:RunInstances"
        Resource = local.worker_arn
        Condition = {
          ArnEquals = { "ec2:LaunchTemplate" = aws_launch_template.worker.arn }
          StringEquals = {
            "aws:RequestTag/Project" = var.name
            "aws:RequestTag/Role"    = "worker"
            "ec2:InstanceType"       = var.instance_type
          }
        }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = local.worker_arn
        Condition = { StringEquals = { "ec2:CreateAction" = "RunInstances", "aws:RequestTag/Project" = var.name, "aws:RequestTag/Role" = "worker" } }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:TerminateInstances"
        Resource  = local.worker_arn
        Condition = { StringEquals = { "ec2:ResourceTag/Project" = var.name, "ec2:ResourceTag/Role" = "worker" } }
      }
    ]
  })
}

locals {
  invoke_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = local.function_arn
    }]
  })
}

resource "aws_iam_policy" "client" {
  name   = "${var.name}-invoke"
  policy = local.invoke_policy
}

resource "aws_iam_role_policy" "tick" {
  role   = aws_iam_role.service["tick"].id
  policy = local.invoke_policy
}
