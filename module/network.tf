data "aws_availability_zones" "standard" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

locals {
  cluster_tags = merge(var.tags, { Application = "RabbitMQ", Cluster = var.name, ManagedBy = "Terraform" })
  az_count     = var.multi_az ? 3 : 1
  azs          = length(var.availability_zones) > 0 ? var.availability_zones : slice(sort(data.aws_availability_zones.standard.names), 0, min(local.az_count, length(data.aws_availability_zones.standard.names)))
  zones        = { for i, az in local.azs : az => i }
  domain       = "${var.name}.internal"
  brokers      = { for i in range(var.node_count) : "rmq-${i + 1}" => local.azs[i % length(local.azs)] }
  hosts        = merge(local.brokers, { test = local.azs[0] })
}

resource "aws_vpc" "cluster" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(local.cluster_tags, { Name = var.name })
  lifecycle {
    precondition {
      condition     = length(local.azs) == local.az_count && length(distinct(local.azs)) == local.az_count && length(setsubtract(local.azs, data.aws_availability_zones.standard.names)) == 0
      error_message = "Select one available standard AZ for single-AZ or three distinct available standard AZs for multi-AZ."
    }
  }
}

resource "aws_internet_gateway" "egress" {
  tags   = local.cluster_tags
  vpc_id = aws_vpc.cluster.id
}

resource "aws_subnet" "public" {
  for_each          = local.zones
  vpc_id            = aws_vpc.cluster.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value)
  tags              = merge(local.cluster_tags, { Name = "${var.name}-egress-${each.key}" })
}

resource "aws_subnet" "private" {
  for_each          = local.zones
  vpc_id            = aws_vpc.cluster.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 16 + each.value)
  tags              = merge(local.cluster_tags, { Name = "${var.name}-private-${each.key}" })
}

resource "aws_route_table" "public" {
  tags   = local.cluster_tags
  vpc_id = aws_vpc.cluster.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.egress.id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = local.zones
  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  tags     = local.cluster_tags
  for_each = local.zones
  domain   = "vpc"
}

resource "aws_nat_gateway" "egress" {
  tags          = local.cluster_tags
  for_each      = local.zones
  subnet_id     = aws_subnet.public[each.key].id
  allocation_id = aws_eip.nat[each.key].id
  depends_on    = [aws_internet_gateway.egress]
}

resource "aws_route_table" "private" {
  tags     = local.cluster_tags
  for_each = local.zones
  vpc_id   = aws_vpc.cluster.id
}

resource "aws_route" "private_egress" {
  for_each               = local.zones
  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.egress[each.key].id
}

resource "aws_vpc_peering_connection" "source" {
  count       = var.source_network == null ? 0 : 1
  vpc_id      = aws_vpc.cluster.id
  peer_vpc_id = var.source_network.vpc_id
  auto_accept = true
  tags        = merge(local.cluster_tags, { Name = "${var.name}-to-source" })
}

resource "aws_route" "to_source" {
  for_each                  = var.source_network == null ? {} : local.zones
  route_table_id            = aws_route_table.private[each.key].id
  destination_cidr_block    = var.source_network.cidr
  vpc_peering_connection_id = aws_vpc_peering_connection.source[0].id
}

resource "aws_route_table_association" "private" {
  for_each       = local.zones
  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_route53_zone" "private" {
  tags = local.cluster_tags
  name = local.domain
  vpc {
    vpc_id = aws_vpc.cluster.id
  }
  dynamic "vpc" {
    for_each = var.source_network == null ? [] : [var.source_network.vpc_id]
    content {
      vpc_id = vpc.value
    }
  }
}
