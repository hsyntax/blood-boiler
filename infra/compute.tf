data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]
  dynamic "filter" {
    for_each = var.ami_id == null ? [] : [var.ami_id]
    content {
      name   = "image-id"
      values = [filter.value]
    }
  }
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

locals {
  bootstrap = templatefile("${path.module}/cloud-init.tftpl", {
    launcher    = file("${path.module}/../worker/sccache.sh")
    region      = var.region
    bucket      = aws_s3_bucket.builder.id
    controller  = var.name
    audience    = tailscale_federated_identity.worker.audience
    client_id   = tailscale_federated_identity.worker.id
    slots       = var.instance_type == "c8id.8xlarge" ? 4 : 8
    poweroff    = var.max_seconds + 120
    artifacts   = { for key, obj in aws_s3_object.artifact : key => obj.key }
    digests     = local.artifacts
    cache_scope = sha256("v2:linux-x86_64:${data.aws_ami.ubuntu.id}:${local.artifacts["toolchain.tar.zst"]}:${local.artifacts["cache"]}")
  })
}

resource "aws_launch_template" "worker" {
  name_prefix                          = "${var.name}-"
  update_default_version               = true
  image_id                             = data.aws_ami.ubuntu.id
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
    device_name = data.aws_ami.ubuntu.root_device_name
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
