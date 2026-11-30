# Tests for the environment's security groups and their rules (task 10.3, design:
# Security groups). Mock AWS provider, no AWS calls. security_groups.tests.ps1 checks
# that the module declares no other rules.

mock_provider "aws" {}

# Group IDs are computed by AWS. One fixed ID per group, so the tests can tell which rule
# refers to which group.
override_resource {
  target          = aws_security_group.alb
  override_during = plan
  values          = { id = "sg-alb" }
}
override_resource {
  target          = aws_security_group.service
  override_during = plan
  values          = { id = "sg-service" }
}
override_resource {
  target          = aws_security_group.database
  override_during = plan
  values          = { id = "sg-database" }
}

variables {
  environment      = "prod"
  project          = yamldecode(file("tests/fixture-settings.yaml")).project
  aws              = yamldecode(file("tests/fixture-settings.yaml")).aws
  netops           = yamldecode(file("tests/fixture-settings.yaml")).netops
  gcp              = yamldecode(file("tests/fixture-settings.yaml")).gcp
  oidc             = yamldecode(file("tests/fixture-settings.yaml")).oidc
  settings         = yamldecode(file("tests/fixture-settings.yaml")).environments.prod
  managed_settings = yamldecode(file("tests/fixture-managed-settings.yaml"))
  network = {
    vpc_id           = "vpc-mock"
    app_subnet_ids   = ["subnet-app-az1", "subnet-app-az2"]
    alb_subnet_ids   = ["subnet-alb-az1", "subnet-alb-az2"]
    alb_subnet_cidrs = ["10.231.230.128/26", "10.231.231.128/26"]
    data_subnet_ids  = ["subnet-data-az1", "subnet-data-az2"]
  }
}

run "groups" {
  command = plan

  assert {
    condition = (
      aws_security_group.alb.name == "claude-gateway-prod-alb" &&
      aws_security_group.service.name == "claude-gateway-prod-svc" &&
      aws_security_group.database.name == "claude-gateway-prod-db"
    )
    error_message = "The groups must be claude-gateway-prod-alb, -svc, and -db."
  }
  assert {
    condition     = alltrue([for g in [aws_security_group.alb, aws_security_group.service, aws_security_group.database] : g.vpc_id == "vpc-mock"])
    error_message = "Every group must be in the network stack's VPC."
  }
  assert {
    # Design, Tags: the console's list of groups shows the Name tag, not the group name.
    condition     = alltrue([for g in [aws_security_group.alb, aws_security_group.service, aws_security_group.database] : try(g.tags.Name, null) == g.name])
    error_message = "Each group's Name tag must be its name, such as claude-gateway-prod-alb."
  }
}

run "load_balancer_rules" {
  command = plan

  assert {
    # Requirement 1.4: only the state network reaches the load balancer.
    condition = (
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.security_group_id == "sg-alb" &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.ip_protocol == "tcp" &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.from_port == 443 &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.to_port == 443 &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.prefix_list_id == "pl-0082be12f935f8c02" &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.cidr_ipv4 == null &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.cidr_ipv6 == null &&
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network.referenced_security_group_id == null
    )
    error_message = "The load balancer group must admit TCP 443 from the state network prefix list pl-0082be12f935f8c02 only."
  }
  assert {
    condition = (
      aws_vpc_security_group_egress_rule.alb_to_service.security_group_id == "sg-alb" &&
      aws_vpc_security_group_egress_rule.alb_to_service.ip_protocol == "tcp" &&
      aws_vpc_security_group_egress_rule.alb_to_service.from_port == 8080 &&
      aws_vpc_security_group_egress_rule.alb_to_service.to_port == 8080 &&
      aws_vpc_security_group_egress_rule.alb_to_service.referenced_security_group_id == "sg-service" &&
      aws_vpc_security_group_egress_rule.alb_to_service.cidr_ipv4 == null &&
      aws_vpc_security_group_egress_rule.alb_to_service.prefix_list_id == null
    )
    error_message = "The load balancer group must send TCP 8080 to the service group only."
  }
}

run "service_rules" {
  command = plan

  assert {
    condition = (
      aws_vpc_security_group_ingress_rule.service_from_alb.security_group_id == "sg-service" &&
      aws_vpc_security_group_ingress_rule.service_from_alb.ip_protocol == "tcp" &&
      aws_vpc_security_group_ingress_rule.service_from_alb.from_port == 8080 &&
      aws_vpc_security_group_ingress_rule.service_from_alb.to_port == 8080 &&
      aws_vpc_security_group_ingress_rule.service_from_alb.referenced_security_group_id == "sg-alb" &&
      aws_vpc_security_group_ingress_rule.service_from_alb.cidr_ipv4 == null &&
      aws_vpc_security_group_ingress_rule.service_from_alb.prefix_list_id == null
    )
    error_message = "The service group must admit TCP 8080 from this environment's load balancer group only."
  }
  assert {
    # Google, AWS APIs, and the IdP, through the Transit Gateway (design: Egress).
    condition = (
      aws_vpc_security_group_egress_rule.service_https_out.security_group_id == "sg-service" &&
      aws_vpc_security_group_egress_rule.service_https_out.ip_protocol == "tcp" &&
      aws_vpc_security_group_egress_rule.service_https_out.from_port == 443 &&
      aws_vpc_security_group_egress_rule.service_https_out.to_port == 443 &&
      aws_vpc_security_group_egress_rule.service_https_out.cidr_ipv4 == "0.0.0.0/0" &&
      aws_vpc_security_group_egress_rule.service_https_out.cidr_ipv6 == null &&
      aws_vpc_security_group_egress_rule.service_https_out.prefix_list_id == null &&
      aws_vpc_security_group_egress_rule.service_https_out.referenced_security_group_id == null
    )
    error_message = "The service group must send TCP 443 to 0.0.0.0/0, and nothing else on that rule."
  }
  assert {
    condition = (
      aws_vpc_security_group_egress_rule.service_to_database.security_group_id == "sg-service" &&
      aws_vpc_security_group_egress_rule.service_to_database.ip_protocol == "tcp" &&
      aws_vpc_security_group_egress_rule.service_to_database.from_port == 5432 &&
      aws_vpc_security_group_egress_rule.service_to_database.to_port == 5432 &&
      aws_vpc_security_group_egress_rule.service_to_database.referenced_security_group_id == "sg-database" &&
      aws_vpc_security_group_egress_rule.service_to_database.cidr_ipv4 == null &&
      aws_vpc_security_group_egress_rule.service_to_database.prefix_list_id == null
    )
    error_message = "The service group must send TCP 5432 to this environment's database group only."
  }
}

run "database_rules" {
  command = plan

  assert {
    # Requirement 4.2: only this environment's tasks reach its database.
    condition = (
      aws_vpc_security_group_ingress_rule.database_from_service.security_group_id == "sg-database" &&
      aws_vpc_security_group_ingress_rule.database_from_service.ip_protocol == "tcp" &&
      aws_vpc_security_group_ingress_rule.database_from_service.from_port == 5432 &&
      aws_vpc_security_group_ingress_rule.database_from_service.to_port == 5432 &&
      aws_vpc_security_group_ingress_rule.database_from_service.referenced_security_group_id == "sg-service" &&
      aws_vpc_security_group_ingress_rule.database_from_service.cidr_ipv4 == null &&
      aws_vpc_security_group_ingress_rule.database_from_service.prefix_list_id == null
    )
    error_message = "The database group must admit TCP 5432 from this environment's service group only. It has no outbound rules (security_groups.tests.ps1)."
  }
}
