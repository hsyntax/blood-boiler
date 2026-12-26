data "aws_ami" "worker" {
  owners = [local.account]
  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
  filter {
    name   = "name"
    values = ["blood-boiler-ubuntu-26.10-amd64-*"]
  }
  filter {
    name   = "tag:BloodBoilerImage"
    values = ["ubuntu-26.10-v1"]
  }
  filter {
    name   = "is-public"
    values = ["false"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

locals {
  # A null per-slot memory limit is calculated from Linux MemTotal at boot.
  worker_profiles = {
    "c8id.4xlarge"  = { slots = 4, cpus = 15, memory_mib = null }
    "c8id.8xlarge"  = { slots = 4, cpus = 28, memory_mib = 14336 }
    "c8id.16xlarge" = { slots = 8, cpus = 56, memory_mib = 14336 }
  }
  bootstrap = templatefile("${path.module}/cloud-init.tftpl", {
    launcher    = file("${path.module}/../worker/sccache.sh")
    region      = var.region
    bucket      = aws_s3_bucket.builder.id
    controller  = var.name
    audience    = tailscale_federated_identity.worker.audience
    client_id   = tailscale_federated_identity.worker.id
    profile     = local.worker_profiles[var.instance_type]
    poweroff    = var.max_seconds + 120
    artifacts   = { for key, obj in aws_s3_object.artifact : key => obj.key }
    digests     = local.artifacts
    cache_scope = sha256("v2:linux-x86_64:${data.aws_ami.worker.id}:${local.artifacts["toolchain.tar.zst"]}:${local.artifacts["cache"]}")
  })
}

resource "aws_launch_template" "worker" {
  name_prefix                          = "${var.name}-"
  update_default_version               = true
  image_id                             = data.aws_ami.worker.id
  instance_type                        = var.instance_type
  user_data                            = base64encode(local.bootstrap)
  instance_initiated_shutdown_behavior = "terminate"
  iam_instance_profile { arn = aws_iam_instance_profile.worker.arn }
  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    delete_on_termination       = true
    subnet_id                   = aws_subnet.builder.id
    security_groups             = [aws_security_group.worker.id]
  }
  block_device_mappings {
    device_name = data.aws_ami.worker.root_device_name
    ebs {
      encrypted             = true
      delete_on_termination = true
      volume_type           = "gp3"
      volume_size           = 20
    }
  }
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  tag_specifications {
    resource_type = "instance"
    tags          = { Name = var.name, Project = var.name, Role = "worker" }
  }
  lifecycle {
    precondition {
      condition     = length(local.bootstrap) < 16384
      error_message = "EC2 user data is limited to 16 KiB."
    }
  }
}
