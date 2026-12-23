data "aws_ec2_instance_type_offerings" "worker" {
  location_type = "availability-zone"
  filter {
    name   = "instance-type"
    values = [var.instance_type]
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  zones = sort(tolist(setintersection(data.aws_ec2_instance_type_offerings.worker.locations, data.aws_availability_zones.available.names)))
}

resource "aws_vpc" "builder" {
  cidr_block           = "10.67.0.0/24"
  enable_dns_hostnames = true
}

resource "aws_subnet" "builder" {
  vpc_id            = aws_vpc.builder.id
  cidr_block        = aws_vpc.builder.cidr_block
  availability_zone = var.availability_zone != null ? var.availability_zone : try(local.zones[0], null)
  lifecycle {
    precondition {
      condition     = var.availability_zone == null ? length(local.zones) > 0 : contains(local.zones, var.availability_zone)
      error_message = "Select a region and zone offering the requested instance type."
    }
  }
}

resource "aws_internet_gateway" "builder" {
  vpc_id = aws_vpc.builder.id
}

resource "aws_route_table" "builder" {
  vpc_id = aws_vpc.builder.id
}

resource "aws_route" "internet" {
  route_table_id         = aws_route_table.builder.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.builder.id
}

resource "aws_route_table_association" "builder" {
  subnet_id      = aws_subnet.builder.id
  route_table_id = aws_route_table.builder.id
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.builder.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.builder.id]
}

# Tailscale SSH travels over outbound connections. No inbound security group rules.
resource "aws_security_group" "worker" {
  name_prefix = "${var.name}-"
  vpc_id      = aws_vpc.builder.id
}

resource "aws_vpc_security_group_egress_rule" "worker" {
  security_group_id = aws_security_group.worker.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}
