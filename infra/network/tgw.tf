# The project's only Transit Gateway resource (Requirement 12.2). The Transit Gateway is
# shared from DOT Netops and accepts attachments automatically.
#
# transit_gateway_default_route_table_association and _propagation are left unset: the
# attachment's owner can't set them on a Transit Gateway shared from another account.
# DOT Netops associates and propagates the attachment (Requirement 14.7, request N3).
resource "aws_ec2_transit_gateway_vpc_attachment" "this" {
  transit_gateway_id     = local.netops.transit_gateway_id
  vpc_id                 = aws_vpc.this.id
  subnet_ids             = [for key, s in aws_subnet.this : s.id if local.subnets[key].tier == "tgw"]
  dns_support            = "enable"
  appliance_mode_support = "disable"

  tags = { Name = local.name }
}
