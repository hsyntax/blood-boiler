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
    defaults = {
      id               = "ami-0123456789abcdef0"
      root_device_name = "/dev/sda1"
      block_device_mappings = [
        { device_name = "/dev/sda1", ebs = { volume_size = "8" } },
        { device_name = "/dev/sdf", ebs = { volume_size = "32" } }
      ]
    }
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
    condition = one([
      for rule in aws_s3_bucket_lifecycle_configuration.builder.rule :
      rule.status == "Enabled" && one(rule.filter).prefix == "cache/" && one(rule.expiration).days == 7
      if rule.id == "expire-cache"
    ])
    error_message = "Expire all cache prefixes after seven days and keep deployment artifacts outside the rule."
  }
  assert {
    condition = (
      one(aws_launch_template.worker.block_device_mappings).device_name == data.aws_ami.ubuntu.root_device_name &&
      one(aws_launch_template.worker.block_device_mappings).ebs[0].volume_size == 8 &&
      one(aws_launch_template.worker.block_device_mappings).ebs[0].volume_type == "gp3" &&
      tobool(one(aws_launch_template.worker.block_device_mappings).ebs[0].encrypted) &&
      tobool(one(aws_launch_template.worker.block_device_mappings).ebs[0].delete_on_termination)
    )
    error_message = "The worker must boot from an encrypted, disposable 8 GiB gp3 volume."
  }
  assert {
    condition = (
      alltrue([for command in [
        "mountpoint -q /srv/boiler",
        "install -d -m 1777 /srv/boiler/tmp /srv/boiler/var-tmp",
        "install -d -m 0700 -o builder -g builder /srv/boiler/worker /srv/boiler/worker/tmp",
        "bind_nvme user-cache /home/builder/.cache",
        "bind_nvme root-cache /root/.cache",
        "bind_nvme system-cache /var/cache",
        "bind_nvme apt-lists /var/lib/apt/lists",
        "bind_nvme docker /var/lib/docker",
        "bind_nvme containerd /var/lib/containerd",
        "work=$(mktemp -d /srv/boiler/install.XXXXXXXX)",
        "cd \"$work\""
      ] : strcontains(split("apt-get", yamldecode(local.bootstrap).runcmd[0])[0], command)]) &&
      !strcontains(local.bootstrap, "bind_nvme worker ") &&
      strcontains(local.bootstrap, "TMPDIR=/srv/boiler/worker/tmp") &&
      strcontains(local.bootstrap, "ln -s /srv/boiler/worker/cargo /home/builder/.cargo") &&
      strcontains(local.bootstrap, "install -m 0755 sccache /usr/local/bin/sccache") &&
      strcontains(local.bootstrap, "-xf toolchain.tar.zst -C /opt/blood") &&
      !strcontains(local.bootstrap, "cd /root")
    )
    error_message = "Mount caches and stage downloads on NVMe before provisioning, keeping installed tools on the root disk."
  }
  assert {
    condition = alltrue([
      for unit in ["docker", "containerd"] : one([
        for file in yamldecode(local.bootstrap).write_files :
        contains(split("\n", file.content), "RequiresMountsFor=/var/lib/${unit}") &&
        contains(split("\n", file.content), "AssertPathIsMountPoint=/var/lib/${unit}")
        if file.path == "/etc/systemd/system/${unit}.service.d/boiler.conf"
      ])
    ])
    error_message = "Docker and containerd must wait for their NVMe mounts on every boot."
  }
  assert {
    condition = (
      can(regex("(?s)upgrade .* docker\\.io\\b.*usermod -aG docker builder.*dpkg-query -W", yamldecode(local.bootstrap).runcmd[0])) &&
      one([for file in yamldecode(local.bootstrap).write_files : (
        can(regex("(?m)^After=.*\\bdocker\\.service\\b", file.content)) &&
        can(regex("(?m)^Requires=.*\\bdocker\\.service\\b", file.content)) &&
        strcontains(file.content, "User=builder") &&
        strcontains(file.content, "ExecStartPre=/usr/bin/docker version")
      ) if file.path == "/etc/systemd/system/blood-worker.service"])
    )
    error_message = "Install Docker before fingerprinting and verify daemon access as builder before advertising the worker."
  }
  assert {
    condition = one([
      for file in yamldecode(local.bootstrap).write_files :
      contains(split("\n", file.content), "RequiresMountsFor=/srv/boiler") &&
      contains(split("\n", file.content), "ConditionPathIsMountPoint=/srv/boiler") &&
      contains(split("\n", file.content), "BindPaths=/srv/boiler/tmp:/tmp /srv/boiler/var-tmp:/var/tmp")
      if file.path == "/etc/systemd/system/tailscaled.service.d/boiler.conf"
    ])
    error_message = "Give SSH jobs NVMe temporary directories without covering the host's /tmp or /var/tmp."
  }
  assert {
    condition = alltrue([
      for unit in ["blood-worker", "blood-checkpoint"] : one([
        for file in yamldecode(local.bootstrap).write_files :
        contains(split("\n", file.content), "RequiresMountsFor=/srv/boiler /home/builder/.cache") &&
        contains(split("\n", file.content), "ConditionPathIsMountPoint=/srv/boiler") &&
        contains(split("\n", file.content), "WorkingDirectory=/srv/boiler/worker")
        if file.path == "/etc/systemd/system/${unit}.service"
      ])
    ])
    error_message = "Both services must check the NVMe mount and run in its worker directory."
  }
  assert {
    condition = (
      aws_subnet.builder.availability_zone == "us-east-1b" &&
      aws_lambda_function.controller.reserved_concurrent_executions == 1 &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_IDLE_SECONDS"] == "300" &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_MAX_SECONDS"] == "10800" &&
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
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "boot + 10920") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "remaining=$((end - boot))") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "--on-boot=\"$remaining\"s") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "--timer-property=DefaultDependencies=no") &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "systemctl --no-block poweroff") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "is-active --quiet blood-lifetime.timer") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "loginctl enable-linger builder") &&
      !strcontains(yamldecode(local.bootstrap).runcmd[0], "libcurl4-openssl-dev") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "install -Dm644 -t /usr/local/include/curl /opt/blood/curl/include/curl/*.h") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "INPUT ( /opt/blood/curl/lib/libcurl.a AS_NEEDED ( -lssl -lcrypto ) )") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "./check-curl") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "/usr/local/bin/rustup-init' | sha256sum -c -") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "runuser -u builder -- env CARGO_HOME=/srv/boiler/worker/cargo") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "--default-toolchain none --profile minimal") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "sccache.tar.gz' | sha256sum -c -") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "/srv/boiler/worker/cache/registry /srv/boiler/worker/cargo/registry") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "sha256sum /usr/bin/clang /usr/bin/ld.lld") &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "BLOOD_CACHE_SCOPE=")
    )
    error_message = "Early independent termination and runtime cache identity are required."
  }
  assert {
    condition = (
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "ConditionFileIsExecutable=/usr/local/bin/sccache") &&
        strcontains(f.content, "ConditionPathIsMountPoint=/srv/boiler") &&
        strcontains(f.content, "WorkingDirectory=/srv/boiler/worker") &&
        strcontains(f.content, "ExecStart=/usr/local/bin/boiler-sccache serve") &&
        strcontains(f.content, "CPUQuota=100%") && strcontains(f.content, "MemoryMax=1G")
      ) if f.path == "/etc/systemd/system/blood-sccache.service"]) &&
      one([for f in yamldecode(local.bootstrap).write_files :
        strcontains(f.content, "Wants=network-online.target blood-sccache.service")
        if f.path == "/etc/systemd/system/blood-worker.service"
      ]) &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "ln -s /srv/boiler/worker/sccache.sock /srv/boiler/worker/cargo/bin/sccache.sock") &&
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "SCCACHE_S3_KEY_PREFIX=") && strcontains(f.content, "SCCACHE_MULTILEVEL_CHAIN=disk,s3") &&
        strcontains(f.content, "SCCACHE_CACHE_SIZE=20G") && strcontains(f.content, "SCCACHE_MAX_FRAME_LENGTH=67108864") &&
        strcontains(f.content, "SCCACHE_CLIENT_SIDE=1") &&
        !strcontains(f.content, "--stop-server")
      ) if f.path == "/usr/local/bin/boiler-sccache"])
    )
    error_message = "Use one optional, resource-limited NVMe and S3 cache with compilation inside each job."
  }
  assert {
    condition = (
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "APT::Machine-ID \"${uuidv5("dns", aws_s3_bucket.builder.id)}\";") &&
        strcontains(f.content, "APT::Periodic::Enable \"0\";")
      ) if f.path == "/etc/apt/apt.conf.d/99blood-boiler"]) &&
      strcontains(split("dpkg-query -W", yamldecode(local.bootstrap).runcmd[0])[0], "--with-new-pkgs upgrade dbus-user-session tailscale")
    )
    error_message = "Apply upgrades before fingerprinting, with consistent phasing and no scheduled package changes."
  }
  assert {
    condition = (
      yamldecode(local.bootstrap).power_state.mode == "reboot" &&
      yamldecode(local.bootstrap).power_state.condition == ["test", "-f", "/run/blood-reboot"] &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "systemctl enable blood-worker.service blood-checkpoint.timer") &&
      can(regex("(?s)if .* /run/reboot-required .*then.*touch /run/blood-reboot.*else.*systemctl start blood-worker.service", yamldecode(local.bootstrap).runcmd[0])) &&
      !strcontains(yamldecode(local.bootstrap).runcmd[0], "--now") &&
      one([for f in yamldecode(local.bootstrap).write_files : strcontains(f.content, "ExecStartPre=/usr/local/bin/blood-profile") if f.path == "/etc/systemd/system/blood-worker.service"])
    )
    error_message = "Only start the worker on the final boot."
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
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "MemTotal:") &&
        strcontains(f.content, "int(($2 / 1024 - 2560) / 4)") &&
        strcontains(f.content, "test \"$memory_mib\" -gt 0") &&
        strcontains(f.content, "echo \"4 15 $memory_mib\" > use-systemd.tmp")
      ) if f.path == "/usr/local/bin/blood-profile"])
    )
    error_message = "The default worker must share 15 vCPUs across four slots and reserve 2.5 GiB for the host and sccache."
  }
  assert {
    condition = (
      length(yamldecode(local.bootstrap).runcmd) == 1 &&
      strcontains(yamldecode(local.bootstrap).runcmd[0], "s3://${aws_s3_bucket.builder.id}/artifacts/${local.artifacts.worker}/worker worker")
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
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "memory_mib=14336") &&
        strcontains(f.content, "echo \"4 28 $memory_mib\" > use-systemd.tmp")
      ) if f.path == "/usr/local/bin/blood-profile"])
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
    ami_id            = "ami-0123456789abcdef0"
  }
  assert {
    condition = (
      aws_subnet.builder.availability_zone == "us-east-1c" &&
      length(aws_subnet.fallback) == 0 &&
      length(aws_vpc_ipv4_cidr_block_association.fallback) == 0 &&
      aws_lambda_function.controller.environment[0].variables["BLOOD_SUBNETS"] == aws_subnet.builder.id &&
      strcontains(yamldecode(local.bootstrap).bootcmd[0], "boot + 3720")
    )
    error_message = "Pinning one AZ must disable fallback while the lifetime remains configurable."
  }
  assert {
    condition = (
      one([for f in yamldecode(local.bootstrap).write_files : trimspace(f.content) if f.path == "/etc/systemd/user/boiler.slice"]) == "[Slice]\nCPUQuota=5600%" &&
      one([for f in yamldecode(local.bootstrap).write_files : (
        strcontains(f.content, "memory_mib=14336") &&
        strcontains(f.content, "echo \"8 56 $memory_mib\" > use-systemd.tmp")
      ) if f.path == "/usr/local/bin/blood-profile"])
    )
    error_message = "The 16xlarge worker must retain eight 14 GiB slots and 56 vCPUs for builds."
  }
}

run "oversized_ami_root" {
  command = plan
  override_data {
    target = data.aws_ami.ubuntu
    values = {
      root_device_name = "/dev/sda1"
      block_device_mappings = [
        { device_name = "/dev/sda1", ebs = { volume_size = "9" } },
        { device_name = "/dev/sdf", ebs = { volume_size = "4" } }
      ]
    }
  }
  expect_failures = [aws_launch_template.worker]
}

run "unknown_ami_root_size" {
  command = plan
  override_data {
    target = data.aws_ami.ubuntu
    values = {
      root_device_name      = "/dev/sda1"
      block_device_mappings = [{ device_name = "/dev/sda1", ebs = {} }]
    }
  }
  expect_failures = [aws_launch_template.worker]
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
