# The state network prefix list, which DOT Netops owns and shares with this account. The
# load balancer admits it by ID (Requirement 1.4). gateway.yaml needs its entries, so a
# change Netops makes reaches the gateway at the next apply (Requirement 1.5).
data "aws_ec2_managed_prefix_list" "state_network" {
  id = local.state_network_prefix_list_id
}

# The load balancer's subnets, in AZ order, for their zone names: CloudWatch's per-zone
# load balancer metrics are keyed by name, such as us-east-2a (monitoring.tf).
data "aws_subnet" "alb" {
  count = length(var.network.alb_subnet_ids)
  id    = var.network.alb_subnet_ids[count.index]
}
