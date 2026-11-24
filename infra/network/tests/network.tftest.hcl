# Tests for the network stack. The mock AWS provider makes no AWS calls and needs no
# credentials, so these run anywhere: terraform -chdir=infra/network test, or test.ps1.
# What terraform test can't see (the backend, the provider block, arguments left unset,
# and that Netops IDs come from the settings file) is checked by network.tests.ps1.
# Which resource types no stack may declare is checked by infra/tests/forbidden-resources.tests.ps1.

# IDs are computed by AWS, so a plan doesn't know them. The mock gives each resource the
# tests compare a fixed ID, so they can check what refers to what.
mock_provider "aws" {
  override_during = plan

  mock_resource "aws_vpc" {
    defaults = { id = "vpc-mock" }
  }
  mock_resource "aws_ec2_transit_gateway_vpc_attachment" {
    defaults = { id = "tgw-attach-mock" }
  }
  mock_resource "aws_vpc_endpoint" {
    defaults = { id = "vpce-mock" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-2:577881328002:log-group:mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { id = "role-mock", arn = "arn:aws:iam::577881328002:role/mock" }
  }
}

# One ID per subnet and route table, so the tests can tell them apart.
override_resource {
  target          = aws_subnet.this["app-az1"]
  override_during = plan
  values          = { id = "subnet-app-az1" }
}
override_resource {
  target          = aws_subnet.this["app-az2"]
  override_during = plan
  values          = { id = "subnet-app-az2" }
}
override_resource {
  target          = aws_subnet.this["alb-az1"]
  override_during = plan
  values          = { id = "subnet-alb-az1" }
}
override_resource {
  target          = aws_subnet.this["alb-az2"]
  override_during = plan
  values          = { id = "subnet-alb-az2" }
}
override_resource {
  target          = aws_subnet.this["data-az1"]
  override_during = plan
  values          = { id = "subnet-data-az1" }
}
override_resource {
  target          = aws_subnet.this["data-az2"]
  override_during = plan
  values          = { id = "subnet-data-az2" }
}
override_resource {
  target          = aws_subnet.this["tgw-az1"]
  override_during = plan
  values          = { id = "subnet-tgw-az1" }
}
override_resource {
  target          = aws_subnet.this["tgw-az2"]
  override_during = plan
  values          = { id = "subnet-tgw-az2" }
}
override_resource {
  target          = aws_route_table.app
  override_during = plan
  values          = { id = "rtb-app" }
}
override_resource {
  target          = aws_route_table.alb
  override_during = plan
  values          = { id = "rtb-alb" }
}
override_resource {
  target          = aws_route_table.data
  override_during = plan
  values          = { id = "rtb-data" }
}
override_resource {
  target          = aws_route_table.tgw
  override_during = plan
  values          = { id = "rtb-tgw" }
}

run "vpc" {
  command = plan

  assert {
    condition     = aws_vpc.this.cidr_block == "10.231.230.0/23"
    error_message = "The VPC must use 10.231.230.0/23, the block DOT Netops assigned (Requirement 14.1)."
  }
  assert {
    condition     = aws_vpc.this.enable_dns_support == true && aws_vpc.this.enable_dns_hostnames == true
    error_message = "The VPC must have DNS resolution and DNS hostnames on (Requirement 14.1)."
  }
  assert {
    # An IPv6 block comes from assign_generated_ipv6_cidr_block or an IPAM pool.
    condition = (
      aws_vpc.this.assign_generated_ipv6_cidr_block == false &&
      aws_vpc.this.ipv6_ipam_pool_id == null &&
      aws_vpc.this.ipv6_netmask_length == null
    )
    error_message = "The VPC must be IPv4 only, with no IPv6 block (Requirement 14.1)."
  }
  assert {
    condition     = aws_vpc.this.instance_tenancy == "default" && aws_vpc.this.tags.Name == "claude-gateway"
    error_message = "The VPC must be named claude-gateway, with default tenancy."
  }
}

run "subnets" {
  command = plan

  assert {
    condition = { for s in aws_subnet.this : s.tags.Name => { az_id = s.availability_zone_id, cidr = s.cidr_block } } == {
      "claude-gateway-app-az1"  = { az_id = "use2-az1", cidr = "10.231.230.0/25" }
      "claude-gateway-alb-az1"  = { az_id = "use2-az1", cidr = "10.231.230.128/26" }
      "claude-gateway-data-az1" = { az_id = "use2-az1", cidr = "10.231.230.192/27" }
      "claude-gateway-tgw-az1"  = { az_id = "use2-az1", cidr = "10.231.230.224/28" }
      "claude-gateway-app-az2"  = { az_id = "use2-az2", cidr = "10.231.231.0/25" }
      "claude-gateway-alb-az2"  = { az_id = "use2-az2", cidr = "10.231.231.128/26" }
      "claude-gateway-data-az2" = { az_id = "use2-az2", cidr = "10.231.231.192/27" }
      "claude-gateway-tgw-az2"  = { az_id = "use2-az2", cidr = "10.231.231.224/28" }
    }
    error_message = "There must be eight subnets, four tiers in each of use2-az1 and use2-az2, placed by AZ ID with the CIDRs from network.availability_zones (Requirement 14.2)."
  }
  assert {
    condition = alltrue([
      for s in aws_subnet.this :
      s.vpc_id == "vpc-mock" && s.map_public_ip_on_launch == false && coalesce(s.assign_ipv6_address_on_creation, false) == false
    ])
    error_message = "Every subnet must be in the VPC and assign no public IP addresses (Requirement 14.3)."
  }
}

run "route_tables" {
  command = plan

  assert {
    condition     = toset([for t in [aws_route_table.app, aws_route_table.alb, aws_route_table.data, aws_route_table.tgw] : t.vpc_id]) == toset(["vpc-mock"])
    error_message = "Every route table must be in the VPC."
  }
  assert {
    condition = (
      length(aws_route_table.app.route) == 1 &&
      one(aws_route_table.app.route).cidr_block == "0.0.0.0/0" &&
      one(aws_route_table.app.route).transit_gateway_id == "tgw-06ff2337c6cc6fb3e" &&
      one(aws_route_table.app.route).destination_prefix_list_id == null &&
      one(aws_route_table.app.route).ipv6_cidr_block == null
    )
    error_message = "The app route table's only route besides local and S3 must be 0.0.0.0/0 to tgw-06ff2337c6cc6fb3e (Requirement 14.4)."
  }
  assert {
    condition = (
      aws_vpc_endpoint_route_table_association.s3.route_table_id == "rtb-app" &&
      aws_vpc_endpoint_route_table_association.s3.vpc_endpoint_id == "vpce-mock"
    )
    error_message = "The S3 gateway endpoint must be associated with the app route table, and only that one (Requirement 14.5)."
  }
  assert {
    condition = (
      length(aws_route_table.alb.route) == 1 &&
      one(aws_route_table.alb.route).destination_prefix_list_id == "pl-0082be12f935f8c02" &&
      one(aws_route_table.alb.route).transit_gateway_id == "tgw-06ff2337c6cc6fb3e" &&
      one(aws_route_table.alb.route).cidr_block == null &&
      one(aws_route_table.alb.route).ipv6_cidr_block == null
    )
    error_message = "The load balancer route table's only route besides local must be the state network prefix list pl-0082be12f935f8c02 to the Transit Gateway (Requirement 14.4)."
  }
  assert {
    # route = [] also makes Terraform remove any route added outside it.
    condition     = length(aws_route_table.data.route) == 0 && length(aws_route_table.tgw.route) == 0
    error_message = "The data and Transit Gateway route tables must have no route besides local (Requirement 14.4)."
  }
  assert {
    condition = { for a in aws_route_table_association.this : a.subnet_id => a.route_table_id } == {
      "subnet-app-az1"  = "rtb-app"
      "subnet-app-az2"  = "rtb-app"
      "subnet-alb-az1"  = "rtb-alb"
      "subnet-alb-az2"  = "rtb-alb"
      "subnet-data-az1" = "rtb-data"
      "subnet-data-az2" = "rtb-data"
      "subnet-tgw-az1"  = "rtb-tgw"
      "subnet-tgw-az2"  = "rtb-tgw"
    }
    error_message = "Each subnet must be associated with its tier's route table, and every subnet must have an association."
  }
  assert {
    condition = [for t in [aws_route_table.app, aws_route_table.alb, aws_route_table.data, aws_route_table.tgw] : t.tags.Name] == [
      "claude-gateway-app", "claude-gateway-alb", "claude-gateway-data", "claude-gateway-tgw",
    ]
    error_message = "The route tables must be named claude-gateway-<tier>."
  }
}

run "transit_gateway_attachment" {
  command = plan

  assert {
    condition     = aws_ec2_transit_gateway_vpc_attachment.this.subnet_ids == toset(["subnet-tgw-az1", "subnet-tgw-az2"])
    error_message = "The attachment must use only the two Transit Gateway subnets (Requirement 14.6)."
  }
  assert {
    condition = (
      aws_ec2_transit_gateway_vpc_attachment.this.transit_gateway_id == "tgw-06ff2337c6cc6fb3e" &&
      aws_ec2_transit_gateway_vpc_attachment.this.vpc_id == "vpc-mock"
    )
    error_message = "The attachment must connect the VPC to tgw-06ff2337c6cc6fb3e."
  }
  assert {
    condition = (
      aws_ec2_transit_gateway_vpc_attachment.this.dns_support == "enable" &&
      aws_ec2_transit_gateway_vpc_attachment.this.appliance_mode_support == "disable"
    )
    error_message = "The attachment must have DNS support on and appliance mode off (Requirement 14.6)."
  }
  assert {
    condition     = aws_ec2_transit_gateway_vpc_attachment.this.tags.Name == "claude-gateway"
    error_message = "The attachment must be named claude-gateway, the name the Netops handoff uses."
  }
}

run "s3_endpoint" {
  command = plan

  assert {
    condition = (
      aws_vpc_endpoint.s3.vpc_id == "vpc-mock" &&
      aws_vpc_endpoint.s3.service_name == "com.amazonaws.us-east-2.s3" &&
      aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway"
    )
    error_message = "The VPC must have an S3 gateway endpoint for us-east-2 (Requirement 14.5)."
  }
  assert {
    condition = [
      for st in jsondecode(aws_vpc_endpoint.s3.policy).Statement : {
        effect    = st.Effect
        principal = st.Principal
        actions   = flatten([st.Action])
        resources = flatten([st.Resource])
        condition = try(st.Condition, null)
      }
      ] == [{
        effect    = "Allow"
        principal = "*"
        actions   = ["s3:GetObject"]
        resources = ["arn:aws:s3:::prod-us-east-2-starport-layer-bucket/*"]
        condition = null
    }]
    error_message = "The S3 endpoint policy must allow only s3:GetObject on arn:aws:s3:::prod-us-east-2-starport-layer-bucket/*, the bucket ECR serves image layers from (Requirement 14.5)."
  }
}

run "dns" {
  command = plan

  assert {
    condition = (
      length(aws_route53_resolver_rule_association.this) == 2 &&
      toset([for a in aws_route53_resolver_rule_association.this : a.resolver_rule_id]) == toset(["rslvr-rr-bf8731d3e8a64c6f9", "rslvr-rr-cb95102f13704e90a"]) &&
      alltrue([for a in aws_route53_resolver_rule_association.this : a.vpc_id == "vpc-mock"])
    )
    error_message = "The VPC must be associated with exactly the two shared Resolver rules (Requirement 14.8)."
  }
  assert {
    condition = (
      aws_route53profiles_association.this.profile_id == "rp-6c18176043df4437" &&
      aws_route53profiles_association.this.resource_id == "vpc-mock"
    )
    error_message = "The VPC must be associated with Route 53 Profile rp-6c18176043df4437 (Requirement 14.8)."
  }
}

run "flow_logs" {
  command = plan

  assert {
    condition = (
      aws_flow_log.this.vpc_id == "vpc-mock" &&
      aws_flow_log.this.traffic_type == "ALL" &&
      aws_flow_log.this.log_destination_type == "cloud-watch-logs" &&
      aws_flow_log.this.log_destination == "arn:aws:logs:us-east-2:577881328002:log-group:mock" &&
      aws_flow_log.this.iam_role_arn == "arn:aws:iam::577881328002:role/mock"
    )
    error_message = "The VPC must send flow logs for all accepted and rejected traffic to its CloudWatch Logs group, delivered by the flow log role (Requirement 14.9)."
  }
  assert {
    condition = (
      aws_cloudwatch_log_group.flow_logs.name == "/vpc/claude-gateway/flow-logs" &&
      aws_cloudwatch_log_group.flow_logs.retention_in_days == 30 &&
      aws_cloudwatch_log_group.flow_logs.kms_key_id == null
    )
    error_message = "Flow logs must go to /vpc/claude-gateway/flow-logs, retained 30 days, with CloudWatch Logs' default encryption (Requirement 14.9)."
  }
  assert {
    # Only VPC Flow Logs, for flow logs in this account, can use the role.
    condition = jsondecode(aws_iam_role.flow_logs.assume_role_policy).Statement == [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = "577881328002" }
        ArnLike      = { "aws:SourceArn" = "arn:aws:ec2:us-east-2:577881328002:vpc-flow-log/*" }
      }
    }]
    error_message = "The flow log role must trust only vpc-flow-logs.amazonaws.com, for flow logs in account 577881328002."
  }
  assert {
    condition = (
      aws_iam_role.flow_logs.name == "claude-gateway-flow-logs" &&
      aws_iam_role_policy.flow_logs.role == "role-mock"
    )
    error_message = "The flow log role must be claude-gateway-flow-logs, with its permissions attached."
  }
  assert {
    # DescribeLogGroups can't be limited to one log group; everything else is.
    condition = { for st in jsondecode(aws_iam_role_policy.flow_logs.policy).Statement : join(",", sort(flatten([st.Action]))) => toset(flatten([st.Resource])) if st.Effect == "Allow" } == {
      "logs:CreateLogStream,logs:DescribeLogStreams,logs:PutLogEvents" = toset([
        "arn:aws:logs:us-east-2:577881328002:log-group:/vpc/claude-gateway/flow-logs",
        "arn:aws:logs:us-east-2:577881328002:log-group:/vpc/claude-gateway/flow-logs:*",
      ])
      "logs:DescribeLogGroups" = toset(["*"])
    }
    error_message = "The flow log role may write only to /vpc/claude-gateway/flow-logs."
  }
}

run "default_security_group" {
  command = plan

  assert {
    condition = (
      aws_default_security_group.this.vpc_id == "vpc-mock" &&
      length(aws_default_security_group.this.ingress) == 0 &&
      length(aws_default_security_group.this.egress) == 0
    )
    error_message = "The VPC's default security group must have no ingress or egress rules (Requirement 14.10)."
  }
}

run "outputs" {
  command = plan

  assert {
    condition     = output.vpc_id == "vpc-mock" && output.vpc_cidr == "10.231.230.0/23"
    error_message = "vpc_id and vpc_cidr must describe the VPC."
  }
  assert {
    condition = (
      output.app_subnet_ids == ["subnet-app-az1", "subnet-app-az2"] &&
      output.alb_subnet_ids == ["subnet-alb-az1", "subnet-alb-az2"] &&
      output.data_subnet_ids == ["subnet-data-az1", "subnet-data-az2"]
    )
    error_message = "app_subnet_ids, alb_subnet_ids, and data_subnet_ids must list each tier's subnets, AZ1 first."
  }
  assert {
    condition     = output.alb_subnet_cidrs == ["10.231.230.128/26", "10.231.231.128/26"]
    error_message = "alb_subnet_cidrs must list the load balancer subnets' CIDRs, AZ1 first. The gateway trusts only these as proxies."
  }
  assert {
    condition     = output.tgw_attachment_id == "tgw-attach-mock"
    error_message = "tgw_attachment_id must be the attachment's ID, which the Netops handoff names."
  }
}

run "default_tags" {
  command = plan

  # network.tests.ps1 checks that the provider's default_tags use local.default_tags.
  assert {
    condition = (
      sort(keys(local.default_tags)) == sort(concat(keys(local.settings.project.tags), ["Environment", "TerraformStack"])) &&
      alltrue([for k, v in local.settings.project.tags : local.default_tags[k] == v]) &&
      local.default_tags.Environment == "shared" &&
      local.default_tags.TerraformStack == "network"
    )
    error_message = "Default tags must be project.tags plus Environment = shared and TerraformStack = network (Requirement 8.9)."
  }
}
