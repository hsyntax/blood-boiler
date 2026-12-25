variable "gateway_host_secret_arn" {
  type        = string
  description = "Regional Secrets Manager ARN with an OpenSSH Ed25519 private host key as SecretString. Use the AWS managed key."
}

variable "gateway_ami_id" {
  type        = string
  description = "Trusted Ubuntu 24.04 amd64 AMI for the public SSH endpoint."
}

variable "gateway_vpc_id" {
  type = string
}

variable "gateway_subnet_id" {
  type        = string
  description = "Public IPv4 subnet in gateway_vpc_id, routed through an internet gateway."
}

variable "gateway_binary" {
  type    = string
  default = "../../dist/gateway"
}

resource "aws_s3_bucket" "gateway" {
  bucket_prefix = "boiler-gateway-"
}

resource "aws_s3_bucket_public_access_block" "gateway" {
  bucket                  = aws_s3_bucket.gateway.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_object" "gateway" {
  bucket                 = aws_s3_bucket.gateway.id
  key                    = "gateway/${filesha256(var.gateway_binary)}"
  source                 = var.gateway_binary
  source_hash            = filesha256(var.gateway_binary)
  server_side_encryption = "AES256"
  depends_on             = [aws_s3_bucket_public_access_block.gateway]

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_iam_role" "gateway" {
  name = "${var.name}-gateway"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "gateway" {
  role = aws_iam_role.gateway.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.api.arn },
      { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = var.gateway_host_secret_arn },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.gateway.arn}/${aws_s3_object.gateway.key}" }
    ]
  })
}

resource "aws_iam_instance_profile" "gateway" {
  name = aws_iam_role.gateway.name
  role = aws_iam_role.gateway.name
}

resource "aws_security_group" "gateway" {
  name_prefix = "${var.name}-gateway-"
  vpc_id      = var.gateway_vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "gateway_ssh" {
  security_group_id = aws_security_group.gateway.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "gateway" {
  for_each          = toset(["80", "443"])
  security_group_id = aws_security_group.gateway.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}

# Keep the public address and interface when replacing the software image.
resource "aws_network_interface" "gateway" {
  subnet_id       = var.gateway_subnet_id
  security_groups = [aws_security_group.gateway.id]
}

resource "aws_eip" "gateway" {
  domain            = "vpc"
  network_interface = aws_network_interface.gateway.id
}

locals {
  gateway_bootstrap = templatefile("${path.module}/gateway.tftpl", {
    config = base64encode(jsonencode({ region = var.region, function = aws_lambda_function.api.function_name }))
    sshd   = filebase64("${path.module}/../../gateway/sshd_config")
    api    = filebase64("${path.module}/../boiler-api")
    setup = base64encode(jsonencode({
      bucket = aws_s3_bucket.gateway.id
      key    = aws_s3_object.gateway.key
      digest = filesha256(var.gateway_binary)
      region = var.region
      secret = var.gateway_host_secret_arn
    }))
  })
}

resource "aws_instance" "gateway" {
  ami                         = var.gateway_ami_id
  instance_type               = "t3.micro"
  iam_instance_profile        = aws_iam_instance_profile.gateway.name
  user_data                   = local.gateway_bootstrap
  user_data_replace_on_change = true
  tags                        = { Name = "${var.name}-gateway" }

  primary_network_interface {
    network_interface_id = aws_network_interface.gateway.id
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_protocol_ipv6          = "disabled"
  }

  root_block_device {
    encrypted             = true
    delete_on_termination = true
  }

  lifecycle {
    precondition {
      condition     = length(local.gateway_bootstrap) <= 16384
      error_message = "Gateway cloud-init exceeds EC2's user data limit."
    }
  }
  depends_on = [aws_eip.gateway, aws_iam_role_policy.gateway, aws_vpc_security_group_egress_rule.gateway]
}

output "gateway_public_ip" {
  value = aws_eip.gateway.public_ip
}
