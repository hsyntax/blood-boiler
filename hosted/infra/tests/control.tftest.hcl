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
}

run "standalone_authentication" {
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
    condition     = length(aws_iam_role.service) == 1 && aws_lambda_function.api.package_type == "Image" && toset(keys(aws_lambda_function.api.environment[0].variables)) == toset(["TABLE", "OTP_KEY", "FROM_EMAIL", "PREFIX"])
    error_message = "The auth service requires only its table, OTP key, sender and name."
  }
  assert {
    condition     = aws_dynamodb_table.auth.ttl[0].enabled && aws_kms_key.verification.key_usage == "GENERATE_VERIFY_MAC"
    error_message = "Verification codes require TTL and keyed verifiers."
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
