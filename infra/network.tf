data "aws_ec2_instance_type_offerings" "worker" {
  location_type = "availability-zone"
  filter {
    name   = "instance-type"
    values = [var.instance_type]
  }
}

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

locals {
  zones = sort(tolist(setintersection(data.aws_ec2_instance_type_offerings.worker.locations, data.aws_availability_zones.available.names)))
  # Keep subnet CIDRs stable if the offerings change. An explicit zone pins
  # the entire deployment there, including launches retried after rejection.
  fallback_zones = {
    for zone in local.zones : zone => index(sort(data.aws_availability_zones.available.names), zone)
    if var.availability_zone == null && zone != local.zones[0]
  }
  worker_subnets = concat([aws_subnet.builder.id], [for subnet in aws_subnet.fallback : subnet.id])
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

# The original primary subnet fills the VPC's first CIDR. Use a secondary
# range so adding fallback zones never requires replacing the primary.
resource "aws_vpc_ipv4_cidr_block_association" "fallback" {
  count      = length(local.fallback_zones) > 0 ? 1 : 0
  vpc_id     = aws_vpc.builder.id
  cidr_block = "10.67.1.0/24"
}

resource "aws_subnet" "fallback" {
  for_each          = local.fallback_zones
  vpc_id            = aws_vpc_ipv4_cidr_block_association.fallback[0].vpc_id
  cidr_block        = cidrsubnet(aws_vpc_ipv4_cidr_block_association.fallback[0].cidr_block, 4, each.value)
  availability_zone = each.key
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

resource "aws_route_table_association" "fallback" {
  for_each       = aws_subnet.fallback
  subnet_id      = each.value.id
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
