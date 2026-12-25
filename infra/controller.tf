resource "aws_cloudwatch_log_group" "controller" {
  name              = "/aws/lambda/${var.name}"
  retention_in_days = 7
}

resource "aws_lambda_function" "controller" {
  function_name                  = var.name
  role                           = aws_iam_role.service["controller"].arn
  architectures                  = ["x86_64"]
  package_type                   = "Image"
  image_uri                      = "${aws_ecr_repository.controller.repository_url}@${var.controller_image_digest}"
  memory_size                    = 1024
  timeout                        = 90
  publish                        = var.hosted
  reserved_concurrent_executions = 1
  environment {
    variables = merge({
      BLOOD_TABLE          = aws_dynamodb_table.controller.name
      BLOOD_TEMPLATE       = aws_launch_template.worker.id
      BLOOD_PROJECT        = var.name
      BLOOD_SUBNETS        = join(",", local.worker_subnets)
      BLOOD_SECURITY_GROUP = aws_security_group.worker.id
      BLOOD_IDLE_SECONDS   = tostring(var.idle_seconds)
      BLOOD_MAX_SECONDS    = tostring(var.max_seconds)
    }, var.hosted ? { BLOOD_HOSTED_ARN = local.function_arn } : {})
  }

  lifecycle {
    precondition {
      condition     = var.controller_image_digest != ""
      error_message = "Bootstrap the ECR repository and push the controller image first. See README.md."
    }
    precondition {
      condition     = var.max_seconds > var.idle_seconds
      error_message = "The maximum lifetime must exceed the idle grace period."
    }
  }
  depends_on = [
    aws_iam_role_policy.controller, aws_iam_role_policy.worker,
    aws_route.internet, aws_route_table_association.builder, aws_route_table_association.fallback,
    aws_vpc_security_group_egress_rule.worker, aws_vpc_endpoint.s3
  ]
}

resource "aws_cloudwatch_metric_alarm" "controller_errors" {
  alarm_name          = "${var.name}-controller-errors"
  alarm_description   = "Inspect the controller logs and worker leases for failed lifecycle operations."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.controller.function_name }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
}

resource "aws_scheduler_schedule" "tick" {
  name                = "${var.name}-tick"
  schedule_expression = "rate(1 minute)"
  flexible_time_window { mode = "OFF" }
  target {
    arn      = aws_lambda_function.controller.arn
    role_arn = aws_iam_role.service["tick"].arn
    input    = jsonencode({ action = "tick" })
    retry_policy {
      maximum_event_age_in_seconds = 120
      maximum_retry_attempts       = 2
    }
  }
  depends_on = [aws_iam_role_policy.tick]
}

output "controller_repository_url" {
  value = aws_ecr_repository.controller.repository_url
}

output "controller_name" {
  value = aws_lambda_function.controller.function_name
}

output "cache_bucket" {
  value = aws_s3_bucket.builder.id
}

output "client_policy_arn" {
  value = one(aws_iam_policy.client[*].arn)
}

# Worker credentials may only submit reports. The Runtime API provides the
# invoked ARN used to enforce the distinction inside the same serialized loop.
resource "aws_lambda_alias" "report" {
  count            = var.hosted ? 1 : 0
  name             = "report"
  function_name    = aws_lambda_function.controller.function_name
  function_version = aws_lambda_function.controller.version
}

output "tenant" {
  description = "Non-secret hosted stack configuration for gateway registration."
  value = var.hosted ? {
    controller     = aws_lambda_function.controller.function_name
    group          = aws_security_group.worker.id
    template       = aws_launch_template.worker.id
    project        = var.name
    region         = var.region
    worker_role    = aws_iam_role.service["worker"].arn
    worker_role_id = aws_iam_role.service["worker"].unique_id
    bucket         = aws_s3_bucket.builder.id
  } : null
}
