# Names in dot.state.oh.us, proxyoit.ohio.gov, and the Netops private hosted zones
# resolve through DOT Netops' shared DNS (Requirement 14.8). Everything else resolves
# through the VPC's Amazon-provided resolver.

resource "aws_route53_resolver_rule_association" "this" {
  for_each = toset(local.netops.resolver_rule_ids)

  name             = local.name
  resolver_rule_id = each.key
  vpc_id           = aws_vpc.this.id
}

resource "aws_route53profiles_association" "this" {
  name        = local.name
  profile_id  = local.netops.route53_profile_id
  resource_id = aws_vpc.this.id
}
