# The environment's three security groups and their rules (design: Security groups). Each
# rule is its own resource; the groups have no inline rules, because the two kinds
# overwrite each other. Terraform removes AWS's default allow-all egress rule when it
# creates a group, so a group has only the egress rules declared here. The database group
# has none.

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "${local.name} load balancer"
  vpc_id      = var.network.vpc_id

  tags = { Name = "${local.name}-alb" }
}

resource "aws_security_group" "service" {
  name        = "${local.name}-svc"
  description = "${local.name} gateway tasks"
  vpc_id      = var.network.vpc_id

  tags = { Name = "${local.name}-svc" }
}

resource "aws_security_group" "database" {
  name        = "${local.name}-db"
  description = "${local.name} database"
  vpc_id      = var.network.vpc_id

  tags = { Name = "${local.name}-db" }
}

# Load balancer: HTTPS in from the state network only (Requirement 1.4), and out to the
# tasks.

resource "aws_vpc_security_group_ingress_rule" "alb_https_from_state_network" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from the state network"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = local.state_network_prefix_list_id
}

resource "aws_vpc_security_group_egress_rule" "alb_to_service" {
  security_group_id            = aws_security_group.alb.id
  description                  = "To the gateway tasks"
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  referenced_security_group_id = aws_security_group.service.id
}

# Gateway tasks: in from this environment's load balancer only; out to HTTPS anywhere
# (Google, AWS APIs, the IdP, through the Transit Gateway) and to this environment's
# database.

resource "aws_vpc_security_group_ingress_rule" "service_from_alb" {
  security_group_id            = aws_security_group.service.id
  description                  = "From this environment's load balancer"
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  referenced_security_group_id = aws_security_group.alb.id
}

resource "aws_vpc_security_group_egress_rule" "service_https_out" {
  security_group_id = aws_security_group.service.id
  description       = "HTTPS to Google, AWS APIs, and the IdP"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "service_to_database" {
  security_group_id            = aws_security_group.service.id
  description                  = "To this environment's database"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.database.id
}

# Database: in from this environment's tasks only (Requirement 4.2).

resource "aws_vpc_security_group_ingress_rule" "database_from_service" {
  security_group_id            = aws_security_group.database.id
  description                  = "From this environment's gateway tasks"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.service.id
}
