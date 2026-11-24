# The VPC both environments share (design D10). It has no internet gateway or NAT
# gateway: the app subnets reach the internet through the Transit Gateway and the Netops
# shared services VPC.

resource "aws_vpc" "this" {
  cidr_block                       = local.network.vpc_cidr
  instance_tenancy                 = "default"
  enable_dns_support               = true
  enable_dns_hostnames             = true
  assign_generated_ipv6_cidr_block = false # IPv4 only (Requirement 14.1)

  tags = { Name = local.network.vpc_name }
}

# Four tiers in each AZ, placed by AZ ID, because AZ names map to different physical
# zones in each account.
resource "aws_subnet" "this" {
  for_each = local.subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone_id    = each.value.az_id
  map_public_ip_on_launch = false

  tags = { Name = "${local.name}-${each.key}" }
}

# One route table per tier, so each tier reaches only what it needs (Requirement 14.4).
# Routes are written inline, so Terraform also removes any route added outside it. Routes
# to the Transit Gateway need the attachment to exist first.

resource "aws_route_table" "app" {
  vpc_id = aws_vpc.this.id

  # Internet traffic and the state network, through the Netops shared services VPC. S3
  # traffic takes the gateway endpoint's route instead (endpoints.tf).
  route {
    cidr_block         = "0.0.0.0/0"
    transit_gateway_id = local.netops.transit_gateway_id
  }

  tags       = { Name = "${local.name}-app" }
  depends_on = [aws_ec2_transit_gateway_vpc_attachment.this]
}

resource "aws_route_table" "alb" {
  vpc_id = aws_vpc.this.id

  # The load balancers answer only developers, so they get no internet route.
  route {
    destination_prefix_list_id = local.netops.state_network_prefix_list_id
    transit_gateway_id         = local.netops.transit_gateway_id
  }

  tags       = { Name = "${local.name}-alb" }
  depends_on = [aws_ec2_transit_gateway_vpc_attachment.this]
}

resource "aws_route_table" "data" {
  vpc_id = aws_vpc.this.id
  route  = [] # local only
  tags   = { Name = "${local.name}-data" }
}

resource "aws_route_table" "tgw" {
  vpc_id = aws_vpc.this.id
  route  = [] # local only
  tags   = { Name = "${local.name}-tgw" }
}

locals {
  route_table_ids = {
    app  = aws_route_table.app.id
    alb  = aws_route_table.alb.id
    data = aws_route_table.data.id
    tgw  = aws_route_table.tgw.id
  }
}

resource "aws_route_table_association" "this" {
  for_each = local.subnets

  subnet_id      = aws_subnet.this[each.key].id
  route_table_id = local.route_table_ids[each.value.tier]
}

# Managed with no rules, so nothing that falls back to it can send or receive traffic
# (Requirement 14.10).
resource "aws_default_security_group" "this" {
  vpc_id  = aws_vpc.this.id
  ingress = []
  egress  = []

  tags = { Name = "${local.name}-default-unused" }
}
