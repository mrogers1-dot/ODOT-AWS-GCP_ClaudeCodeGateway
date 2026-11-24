# Read by both environment stacks through terraform_remote_state. Subnet lists are in AZ
# order, AZ1 first.

locals {
  subnets_by_tier = {
    for tier in distinct([for s in local.subnets : s.tier]) :
    tier => [for az_key in sort(keys(local.azs)) : aws_subnet.this["${tier}-${az_key}"]]
  }
}

output "vpc_id" {
  description = "The shared VPC."
  value       = aws_vpc.this.id
}

output "vpc_cidr" {
  description = "The shared VPC's CIDR block."
  value       = aws_vpc.this.cidr_block
}

output "app_subnet_ids" {
  description = "Subnets for the gateway tasks of both environments."
  value       = local.subnets_by_tier.app[*].id
}

output "alb_subnet_ids" {
  description = "Subnets for both environments' load balancers."
  value       = local.subnets_by_tier.alb[*].id
}

output "alb_subnet_cidrs" {
  description = "The load balancer subnets' CIDR blocks, which the gateway trusts as proxies."
  value       = local.subnets_by_tier.alb[*].cidr_block
}

output "data_subnet_ids" {
  description = "Subnets for both environments' databases."
  value       = local.subnets_by_tier.data[*].id
}

output "tgw_attachment_id" {
  description = "The Transit Gateway attachment, which the DOT Netops request (N3) names."
  value       = aws_ec2_transit_gateway_vpc_attachment.this.id
}
