# The environment's three security groups. Task 10.3 adds their rules.

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "${local.name} load balancer"
  vpc_id      = var.network.vpc_id
}

resource "aws_security_group" "service" {
  name        = "${local.name}-svc"
  description = "${local.name} gateway tasks"
  vpc_id      = var.network.vpc_id
}

resource "aws_security_group" "database" {
  name        = "${local.name}-db"
  description = "${local.name} database"
  vpc_id      = var.network.vpc_id
}
