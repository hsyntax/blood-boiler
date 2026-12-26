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
  # Resolve the bucket ID at plan time so the cloud-init template can render.
  override_resource {
    target          = aws_s3_bucket.gateway
    override_during = plan
    values          = { id = "test-gateway-artifacts" }
  }
  assert {
    condition     = aws_instance.gateway.instance_type == "t3a.nano" && strcontains(local.gateway_bootstrap, "MaxConnections=64\n")
    error_message = "The standalone gateway should use t3a.nano and allow 64 concurrent API connections."
  }
  assert {
    condition = alltrue([for fn in [aws_lambda_function.api, aws_lambda_function.sweep, aws_lambda_function.sign] :
    fn.package_type == "Image" && fn.timeout < 100])
    error_message = "The Blood functions must exit before the account lock expires."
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
  assert {
    condition     = length(local.ses_resources) == 1
    error_message = "Senders without a default configuration set need only the SES identity permission."
  }
}

run "sender_with_default_configuration_set" {
  command = plan
  variables {
    ses_configuration_set = "transactional"
  }
  assert {
    condition     = length(local.ses_resources) == 2 && endswith(local.ses_resources[1], ":configuration-set/transactional")
    error_message = "Authorize only the specified configuration set alongside the sender."
  }
}

run "isolated_signer" {
  command = apply
  plan_options {
    target = [aws_lambda_function.sign, aws_lambda_function.api]
  }
  override_resource {
    target = aws_iam_role.service["sign"]
    values = { arn = "arn:aws:iam::123456789012:role/boiler-sign" }
  }
  override_resource {
    target = aws_iam_role.service["api"]
    values = { arn = "arn:aws:iam::123456789012:role/boiler-api" }
  }
  assert {
    condition = (
      one(aws_lambda_function.sign.image_config).entry_point[0] == "/var/runtime/signer" &&
      aws_lambda_function.sign.image_uri == aws_lambda_function.api.image_uri &&
      aws_lambda_function.sign.role == aws_iam_role.service["sign"].arn &&
      aws_lambda_function.sign.role != aws_lambda_function.api.role &&
      aws_lambda_function.sign.environment[0].variables == tomap({ PREFIX = var.name })
    )
    error_message = "The signer must use its own executable and role with only the CA prefix."
  }
  assert {
    condition = (
      strcontains(aws_iam_role_policy.sign.policy, "/ca/*") &&
      !strcontains(aws_iam_role_policy.api.policy, "/ca/") &&
      !strcontains(aws_iam_role_policy.sign.policy, "/tailnet/") &&
      !strcontains(aws_iam_role_policy.sign.policy, "DeleteSecret")
    )
    error_message = "CA access must stay isolated from the account API and tailnet secrets."
  }
}
