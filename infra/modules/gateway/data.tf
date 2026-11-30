# The state network prefix list, which DOT Netops owns and shares with this account. The
# load balancer admits it by ID (Requirement 1.4). gateway.yaml needs its entries, so a
# change Netops makes reaches the gateway at the next apply (Requirement 1.5).
data "aws_ec2_managed_prefix_list" "state_network" {
  id = local.state_network_prefix_list_id
}
