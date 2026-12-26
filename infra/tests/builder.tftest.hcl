mock_provider "aws" {
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/blood-boiler" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/blood-boiler" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:123456789012:function:blood-boiler" }
  }
  mock_resource "aws_ecr_repository" {
    defaults = { repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/blood-boiler" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d"] }
  }
  mock_data "aws_ec2_instance_type_offerings" {
    defaults = { locations = ["us-east-1d", "us-east-1b", "us-east-1c"] }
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
  ami_id                  = "ami-0123456789abcdef0"
  controller_image_digest = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
}

run "single_builder" {
  command = apply
  assert {
    condition = (
      one(data.aws_ami.worker.owners) == "123456789012" &&
      { for f in data.aws_ami.worker.filter : f.name => one(f.values) } == {
        image-id               = var.ami_id
        name                   = "blood-boiler-ubuntu-26.10-amd64-*"
        "tag:BloodBoilerImage" = "ubuntu-26.10-v1"
        is-public              = "false"
        architecture           = "x86_64"
        root-device-type       = "ebs"
        state                  = "available"
      }
    )
    error_message = "Only the specified private worker AMI in this account may be selected."
  }
  assert {
    condition = (
      aws_launch_template.worker.image_id == var.ami_id &&
      one([for arn in flatten([
        for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s.Resource if s.Action == "ec2:RunInstances"
      ]) : arn if strcontains(arn, "::image/")]) == "arn:aws:ec2:${var.region}::image/${var.ami_id}" &&
      strcontains(local.bootstrap, sha256("v2:linux-x86_64:${var.ami_id}:${local.artifacts["toolchain.tar.zst"]}:${local.artifacts["cache"]}"))
    )
    error_message = "The launch template, controller and snapshot cache must use the pinned private worker AMI."
  }
  assert {
    condition = (
      aws_subnet.builder.availability_zone == "us-east-1b" &&
      aws_lambda_function.controller.reserved_concurrent_executions == 1 &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_IDLE_SECONDS"] == "600" &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_MAX_SECONDS"] == "21600" &&
      aws_launch_template.worker.metadata_options[0].http_tokens == "required" &&
      aws_launch_template.worker.update_default_version
    )
    error_message = "Worker location, metadata or controller serialization regressed."
  }
  assert {
    condition = (
      aws_lambda_function.controller.environment[0].variables["BLOOD_PROJECT"] == var.name &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_SECURITY_GROUP"] == aws_security_group.worker.id &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_SUBNETS"] == join(",", [
        aws_subnet.builder.id, aws_subnet.fallback["us-east-1c"].id, aws_subnet.fallback["us-east-1d"].id
      ]) &&
      aws_subnet.builder.cidr_block == "10.67.0.0/24" &&
      length(aws_subnet.fallback) == 2 &&
      aws_subnet.fallback["us-east-1c"].cidr_block != aws_subnet.fallback["us-east-1d"].cidr_block &&
      alltrue([for route in aws_route_table_association.fallback : route.route_table_id == aws_route_table.builder.id])
    )
    error_message = "The controller must receive the primary subnet followed by routed, supported fallback zones."
  }
  assert {
    condition = (
      aws_launch_template.worker.instance_initiated_shutdown_behavior == "terminate" &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "--on-boot=21720s") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "--timer-property=DefaultDependencies=no") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "systemctl --no-block poweroff") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "is-active --quiet blood-lifetime.timer")
    )
    error_message = "The independent poweroff timer must be armed and verified before provisioning."
  }
  assert {
    condition = (
      strcontains(yamldecode(local.bootstrap).runcmd[0], "test \"$(cat /etc/blood-boiler-image)\" = ubuntu-26.10-v1") &&
      !strcontains(local.bootstrap, "apt-get") &&
      !strcontains(local.bootstrap, "curl ") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "mountpoint -q /srv/blood") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "loginctl enable-linger builder") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "runuser -u builder -- env CARGO_HOME=/srv/blood/cargo") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "--default-toolchain none --profile minimal") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "ln -s /usr/local/bin/sccache /srv/blood/cargo/bin/sccache") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "/srv/blood/cache/registry /srv/blood/cargo/registry") &&
      strcontains(yamldecode(local.bootstrap).write_files[0].content, "SCCACHE_S3_KEY_PREFIX=") &&
      strcontains(yamldecode(local.bootstrap).write_files[0].content, "SCCACHE_SERVER_UDS=") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "sha256sum /usr/bin/clang /usr/bin/ld.lld") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "BLOOD_CACHE_SCOPE=")
    )
    error_message = "Initialize NVMe and fingerprint the installed tools without fetching packages at boot."
  }
  assert {
    condition = alltrue([for setting in [
      "AWS_REGION=${var.region}",
      "BLOOD_CONTROLLER=${var.name}",
      "BLOOD_CACHE_BUCKET=${aws_s3_bucket.builder.id}",
      "TAILSCALE_CLIENT_ID=${tailscale_federated_identity.worker.id}",
      "TAILSCALE_AUDIENCE=${tailscale_federated_identity.worker.audience}",
      "BLOOD_INSTANCE_ID=$(cat /var/lib/cloud/data/instance-id)",
    ] : strcontains(yamldecode(local.bootstrap).runcmd[0], "\n${setting}\n")])
    error_message = "The worker and tailnet units need fresh deployment and instance settings at boot."
  }
  assert {
    condition = (
      aws_scheduler_schedule.tick.schedule_expression == "rate(1 minute)" &&
      aws_scheduler_schedule.tick.target[0].arn == aws_lambda_function.controller.arn &&
      jsondecode(aws_scheduler_schedule.tick.target[0].input).action == "tick" &&
      aws_cloudwatch_metric_alarm.controller_errors.dimensions["FunctionName"] == var.name &&
      aws_cloudwatch_metric_alarm.controller_errors.metric_name == "Errors" &&
      aws_cloudwatch_metric_alarm.controller_errors.threshold == 1
    )
    error_message = "The watchdog or its error alarm is disconnected."
  }
  assert {
    condition = (
      one([for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s if s.Action == "ec2:TerminateInstances"]).Condition.StringEquals == {
        "ec2:ResourceTag/Project" = var.name, "ec2:ResourceTag/Role" = "worker"
      } &&
      one([for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s if s.Action == "iam:PassRole"]).Resource == aws_iam_role.service["worker"].arn &&
      one([for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s if s.Resource == aws_dynamodb_table.controller.arn]).Action == ["dynamodb:GetItem", "dynamodb:PutItem"] &&
      one([for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s if s.Action == "ec2:RunInstances" && s.Resource == local.worker_arn]).Condition.ArnEquals["ec2:LaunchTemplate"] == aws_launch_template.worker.arn &&
      alltrue([for subnet in aws_subnet.fallback : anytrue([
        for s in jsondecode(aws_iam_role_policy.controller.policy).Statement : s.Action == "ec2:RunInstances" && try(contains(s.Resource, subnet.arn), false)
      ])])
    )
    error_message = "Check tag fencing, worker role passing, lease permissions and launch template network scope."
  }
  assert {
    condition = (
      aws_launch_template.worker.instance_type == "c8id.4xlarge" &&
      one([for f in yamldecode(local.bootstrap).write_files : trimspace(f.content) if f.path == "/etc/systemd/user/boiler.slice"]) == "[Slice]\nCPUQuota=1500%" &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "MemTotal:") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "int(($2 / 1024 - 1536) / 4)") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "test \"$memory_mib\" -gt 0") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "echo \"4 15 $memory_mib\" > /srv/blood/use-systemd")
    )
    error_message = "The default worker must share 15 vCPUs across four slots and reserve 1.5 GiB of usable memory."
  }
  assert {
    condition = (
      length(yamldecode(local.bootstrap).runcmd) == 1 &&
      alltrue([for file, digest in local.artifacts :
        strcontains(yamldecode(local.bootstrap).runcmd[0], "s3://${aws_s3_bucket.builder.id}/artifacts/${digest}/${file} ${file}") &&
        strcontains(yamldecode(local.bootstrap).runcmd[0], "'${digest}  ${file}' | sha256sum -c -")
      ])
    )
    error_message = "Invalid provisioning script or missing artifacts."
  }
}

run "previous_default" {
  command = apply
  variables {
    instance_type = "c8id.8xlarge"
  }
  assert {
    condition = (
      one([for f in yamldecode(local.bootstrap).write_files : trimspace(f.content) if f.path == "/etc/systemd/user/boiler.slice"]) == "[Slice]\nCPUQuota=2800%" &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "memory_mib=14336") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "echo \"4 28 $memory_mib\" > /srv/blood/use-systemd")
    )
    error_message = "The 8xlarge worker must retain four 14 GiB slots and 28 vCPUs for builds."
  }
}

run "larger_machine" {
  command = apply
  variables {
    instance_type     = "c8id.16xlarge"
    availability_zone = "us-east-1c"
    max_seconds       = 3600
  }
  assert {
    condition = (
      aws_subnet.builder.availability_zone == "us-east-1c" &&
      length(aws_subnet.fallback) == 0 &&
      length(aws_vpc_ipv4_cidr_block_association.fallback) == 0 &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_SUBNETS"] == aws_subnet.builder.id &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "--on-boot=3720s")
    )
    error_message = "Pinning one AZ must disable fallback while the lifetime remains configurable."
  }
  assert {
    condition = (
      one([for f in yamldecode(local.bootstrap).write_files : trimspace(f.content) if f.path == "/etc/systemd/user/boiler.slice"]) == "[Slice]\nCPUQuota=5600%" &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "memory_mib=14336") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "echo \"8 56 $memory_mib\" > /srv/blood/use-systemd")
    )
    error_message = "The 16xlarge worker must retain eight 14 GiB slots and 56 vCPUs for builds."
  }
}

run "invalid_ami_id" {
  command = plan
  variables {
    ami_id = "latest"
  }
  expect_failures = [var.ami_id]
}

run "unsupported_worker" {
  command = plan
  variables {
    instance_type = "c8id.2xlarge"
  }
  expect_failures = [var.instance_type]
}

run "unavailable_zone" {
  command = plan
  variables {
    availability_zone = "us-east-1a"
  }
  expect_failures = [aws_subnet.builder]
}
