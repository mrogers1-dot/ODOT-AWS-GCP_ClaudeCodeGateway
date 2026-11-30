# The environment's load balancer (design: Load balancer and D1): internal, reachable only
# from the state network through its security group, and the developers' only way in.

resource "aws_lb" "this" {
  name               = "${local.name}-alb"
  internal           = true
  load_balancer_type = "application"
  ip_address_type    = "ipv4"
  subnets            = var.network.alb_subnet_ids
  security_groups    = [aws_security_group.alb.id]

  # Requirement 3.5: a stream can go 3600 s without a byte before it's cut.
  idle_timeout               = 3600
  drop_invalid_header_fields = true
  enable_deletion_protection = true

  # Requirement 9.6. No prefix: logs land under AWSLogs/<account>/, which the bucket
  # policy allows.
  access_logs {
    enabled = true
    bucket  = aws_s3_bucket.alb_logs.id
  }

  tags = { Name = "${local.name}-alb" }

  # Elastic Load Balancing checks it can write to the bucket when logging is turned on.
  depends_on = [aws_s3_bucket_policy.alb_logs]
}

# The only listener: HTTPS on 443. There's no port 80 listener, so nothing redirects
# (Requirement 2.4).
resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  # Through the validation resource, so the listener waits until ACM issues the certificate.
  certificate_arn = aws_acm_certificate_validation.this.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.gateway.arn
  }

  tags = { Name = "${local.name}-https" }
}

# The gateway tasks, registered by IP (Fargate, awsvpc). TLS ends at the load balancer.
resource "aws_lb_target_group" "gateway" {
  name        = "${local.name}-gateway"
  target_type = "ip"
  protocol    = "HTTP"
  port        = 8080
  vpc_id      = var.network.vpc_id

  # Requirement 3.7: longer than the gateway's 25-second drain.
  deregistration_delay = 30

  # Requirement 3.4: /readyz answers 200 only once the gateway and its database are ready.
  health_check {
    enabled             = true
    protocol            = "HTTP"
    path                = "/readyz"
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = { Name = "${local.name}-gateway" }
}
