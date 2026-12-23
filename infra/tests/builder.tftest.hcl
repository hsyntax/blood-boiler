mock_provider "aws" {
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/blood-builder" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/blood-builder" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:123456789012:function:blood-builder" }
  }
  mock_resource "aws_ecr_repository" {
    defaults = { repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/blood-builder" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
  mock_data "aws_ec2_instance_type_offerings" {
    defaults = { locations = ["us-east-1b"] }
  }
  mock_data "aws_ami" {
    defaults = { id = "ami-0123456789abcdef0", root_device_name = "/dev/sda1" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_iam_outbound_web_identity_federation" {
    defaults = { issuer_identifier = "https://issuer.example.org" }
  }
}

mock_provider "tailscale" {}

variables {
  controller_image_digest = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
}

run "single_builder" {
  command = apply
  assert {
    condition = (
      aws_subnet.builder.availability_zone == "us-east-1b" &&
      aws_lambda_function.controller.reserved_concurrent_executions == 1 &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_IDLE_SECONDS"] == "600" &&
      aws_launch_template.worker.metadata_options[0].http_tokens == "required" &&
      aws_launch_template.worker.update_default_version
    )
    error_message = "Worker location, metadata or controller serialization regressed."
  }
  assert {
    condition = (
      length(yamldecode(local.bootstrap).runcmd) == 1 &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "echo 4 > /srv/blood/use-systemd") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "s3://${aws_s3_bucket.builder.id}/artifacts/${local.artifacts.worker}/worker worker")
    )
    error_message = "Invalid provisioning script or missing artifacts."
  }
}

run "larger_machine" {
  command = apply
  variables {
    instance_type = "c8id.16xlarge"
  }
  assert {
    condition     = strcontains(yamldecode(local.bootstrap).runcmd[0], "echo 8 > /srv/blood/use-systemd")
    error_message = "Large instance should have eight build slots."
  }
}

run "unavailable_zone" {
  command = plan
  variables {
    availability_zone = "us-east-1a"
  }
  expect_failures = [aws_subnet.builder]
}
