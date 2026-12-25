mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
}

variables {
  region                  = "us-east-1"
  from_email              = "hello@example.org"
  gateway_ami_id          = "ami-12345678901234567"
  gateway_vpc_id          = "vpc-12345678901234567"
  gateway_subnet_id       = "subnet-12345678901234567"
  gateway_host_secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:host-123456"
  gateway_binary          = "../../gateway/src/main.blood"
  lambda_zip              = "../api/sign.py"
  control_image_digest    = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tenants = {
    "tenant-a" = {
      project        = "tenant-a"
      region         = "us-east-1"
      worker_role    = "arn:aws:iam::123456789012:role/tenant-a-worker"
      worker_role_id = "AROATEST"
      controller     = "tenant-a"
      group          = "sg-12345678901234567"
      template       = "lt-12345678901234567"
      bucket         = "tenant-a-cache"
    }
  }
}

run "isolated_enrollment" {
  command = plan
  assert {
    condition = alltrue([for fn in [aws_lambda_function.api, aws_lambda_function.sweep] :
    fn.package_type == "Image" && fn.timeout < 100]) && aws_lambda_function.sign.runtime == "python3.12"
    error_message = "Only the signer uses Python. Both Blood functions must exit before the account lock expires."
  }
  assert {
    condition     = aws_lambda_alias.enroll["tenant-a"].name == "tenant-a" && aws_lambda_function.api.publish
    error_message = "A worker must have its own qualified enrollment endpoint."
  }
  assert {
    condition     = aws_dynamodb_table.auth.ttl[0].enabled && aws_kms_key.verification.key_usage == "GENERATE_VERIFY_MAC"
    error_message = "Verification codes require TTL and keyed verifiers."
  }
  assert {
    condition = (
      one(aws_dynamodb_table.auth.global_secondary_index).name == "cleanup" &&
      one(aws_dynamodb_table.auth.global_secondary_index).projection_type == "KEYS_ONLY" &&
      aws_cloudwatch_event_rule.cleanup.schedule_expression == "rate(1 minute)" &&
      jsondecode(aws_cloudwatch_event_target.cleanup.input).action == "secrets"
    )
    error_message = "Secret cleanup must run independently of tenant allocation and index only pending keys."
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.gateway_ssh.from_port == 22 && aws_instance.gateway.metadata_options[0].http_tokens == "required"
    error_message = "Expose only the SSH gateway and require IMDSv2."
  }
}
