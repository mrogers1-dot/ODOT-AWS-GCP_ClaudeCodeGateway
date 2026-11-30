# Tests for the environment's database (task 10.6, design: Database). Mock AWS and random
# providers, no AWS calls. rds.tests.ps1 checks what a plan can't show: where the
# write-only password comes from, and that the log groups exist before the instance.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::577881328002:role/mock" }
  }
}

mock_provider "random" {}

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

run "instance" {
  command = plan

  assert {
    # Requirement 4.1: PostgreSQL, major version from the settings; minor upgrades apply on their own.
    condition = (
      aws_db_instance.this.identifier == "claude-gateway-prod" &&
      aws_db_instance.this.engine == "postgres" && aws_db_instance.this.engine_version == "18" &&
      aws_db_instance.this.auto_minor_version_upgrade == true
    )
    error_message = "The database must be claude-gateway-prod, PostgreSQL 18 from the settings, with automatic minor upgrades."
  }
  assert {
    condition = (
      aws_db_instance.this.instance_class == "db.t4g.small" && aws_db_instance.this.multi_az == true &&
      aws_db_instance.this.storage_type == "gp3" && aws_db_instance.this.allocated_storage == 20 &&
      aws_db_instance.this.max_allocated_storage == 100
    )
    error_message = "The class, Multi-AZ setting, and storage (gp3, 20 GiB growing to 100 GiB) must come from the settings."
  }
  assert {
    # Requirement 4.2: reachable only from this environment's tasks.
    condition = (
      aws_db_instance.this.db_subnet_group_name == aws_db_subnet_group.this.name &&
      toset(aws_db_subnet_group.this.subnet_ids) == toset(["subnet-data-az1", "subnet-data-az2"]) &&
      aws_db_instance.this.publicly_accessible == false &&
      toset(aws_db_instance.this.vpc_security_group_ids) == toset(["sg-database"])
    )
    error_message = "The database must be in the data subnets, not publicly accessible, with only the database security group."
  }
  assert {
    # Requirements 4.9 and 10.5.
    condition = (
      aws_db_instance.this.storage_encrypted == true &&
      aws_db_instance.this.kms_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock" &&
      aws_db_instance.this.deletion_protection == true &&
      aws_db_instance.this.skip_final_snapshot == false &&
      aws_db_instance.this.final_snapshot_identifier == "claude-gateway-prod-final" &&
      aws_db_instance.this.copy_tags_to_snapshot == true
    )
    error_message = "The database must be encrypted with the environment's key, protected from deletion, keep a final snapshot, and copy tags to snapshots."
  }
  assert {
    condition = (
      aws_db_instance.this.backup_retention_period == 14 &&
      aws_db_instance.this.backup_window == "05:00-06:00" &&
      aws_db_instance.this.maintenance_window == "sun:07:00-sun:08:00"
    )
    error_message = "Backups must be kept for the settings' days, in the 05:00-06:00 UTC window, with the settings' maintenance window."
  }
  assert {
    # Design, Database: Credentials.
    condition = (
      aws_db_instance.this.db_name == "claude_gateway" && aws_db_instance.this.username == "gateway" &&
      aws_db_instance.this.password == null && aws_db_instance.this.password_wo_version == 1 &&
      aws_db_instance.this.manage_master_user_password == null
    )
    error_message = "The database must be claude_gateway with master user gateway, its password write-only, versioned by credential_generation."
  }
  assert {
    condition     = aws_db_instance.this.tags.Name == "claude-gateway-prod" && aws_db_subnet_group.this.name == "claude-gateway-prod" && aws_db_subnet_group.this.tags.Name == "claude-gateway-prod"
    error_message = "The database and its subnet group must be named, and Name-tagged, claude-gateway-prod."
  }
}

run "development_instance" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    # Its own section of the settings: a smaller, Single-AZ instance, maintained first each week.
    condition = (
      aws_db_instance.this.identifier == "claude-gateway-dev" &&
      aws_db_instance.this.instance_class == "db.t4g.micro" && aws_db_instance.this.multi_az == false &&
      aws_db_instance.this.backup_retention_period == 7 &&
      aws_db_instance.this.maintenance_window == "wed:07:00-wed:08:00"
    )
    error_message = "Development's database must be claude-gateway-dev, db.t4g.micro, Single-AZ, with its own backup retention and maintenance window."
  }
}

run "parameter_group" {
  command = plan

  assert {
    condition = (
      aws_db_parameter_group.this.family == "postgres18" &&
      aws_db_instance.this.parameter_group_name == aws_db_parameter_group.this.name &&
      aws_db_parameter_group.this.name == "claude-gateway-prod-postgres18" &&
      aws_db_parameter_group.this.tags.Name == "claude-gateway-prod-postgres18"
    )
    error_message = "The database must use its own parameter group, claude-gateway-prod-postgres18, of the postgres18 family."
  }
  assert {
    # Requirement 4.3: TLS only. Queries slower than 1 s are logged.
    condition = { for p in aws_db_parameter_group.this.parameter : p.name => p.value } == {
      "rds.force_ssl"              = "1"
      "log_min_duration_statement" = "1000"
    }
    error_message = "The parameter group must set exactly rds.force_ssl = 1 and log_min_duration_statement = 1000."
  }
}

run "monitoring_in_production" {
  command = plan

  assert {
    condition = (
      aws_db_instance.this.database_insights_mode == "standard" &&
      aws_db_instance.this.performance_insights_enabled == true &&
      aws_db_instance.this.performance_insights_retention_period == 7 &&
      aws_db_instance.this.performance_insights_kms_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock"
    )
    error_message = "The database must use Database Insights Standard mode, with its free 7 days of Performance Insights, encrypted with the environment's key."
  }
  assert {
    condition     = toset(aws_db_instance.this.enabled_cloudwatch_logs_exports) == toset(["postgresql", "upgrade"])
    error_message = "The database must export its postgresql and upgrade logs to CloudWatch Logs."
  }
  assert {
    # Created here rather than by RDS, so they have the environment's retention and key.
    condition = (
      toset([for g in aws_cloudwatch_log_group.database : g.name]) == toset([
        "/aws/rds/instance/claude-gateway-prod/postgresql",
        "/aws/rds/instance/claude-gateway-prod/upgrade",
      ]) &&
      alltrue([for g in aws_cloudwatch_log_group.database : g.retention_in_days == 30 && g.kms_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock" && g.tags.Name == g.name])
    )
    error_message = "The database's log groups must be /aws/rds/instance/claude-gateway-prod/postgresql and /upgrade, kept logs.retention_days, encrypted with the environment's key, and Name-tagged."
  }
  assert {
    condition = (
      aws_db_instance.this.monitoring_interval == 60 &&
      length(aws_iam_role.rds_monitoring) == 1 &&
      aws_db_instance.this.monitoring_role_arn == aws_iam_role.rds_monitoring[0].arn
    )
    error_message = "With enhanced_monitoring_seconds: 60, the database must have Enhanced Monitoring every 60 s, through its own role."
  }
  assert {
    condition = (
      aws_iam_role.rds_monitoring[0].name == "claude-gateway-prod-rds-monitoring" &&
      aws_iam_role.rds_monitoring[0].tags.Name == "claude-gateway-prod-rds-monitoring" &&
      jsondecode(aws_iam_role.rds_monitoring[0].assume_role_policy).Statement == [{
        Effect    = "Allow"
        Principal = { Service = "monitoring.rds.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = { StringEquals = { "aws:SourceAccount" = "577881328002" } }
      }] &&
      aws_iam_role_policy_attachment.rds_monitoring[0].role == "claude-gateway-prod-rds-monitoring" &&
      aws_iam_role_policy_attachment.rds_monitoring[0].policy_arn == "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
    )
    error_message = "The monitoring role must be claude-gateway-prod-rds-monitoring, trusted only by RDS monitoring in this account, with AWS's Enhanced Monitoring policy."
  }
}

run "monitoring_in_development" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    # monitoring_role_arn left unset is computed, so the plan can't show it as null.
    condition     = aws_db_instance.this.monitoring_interval == 0 && length(aws_iam_role.rds_monitoring) == 0 && length(aws_iam_role_policy_attachment.rds_monitoring) == 0
    error_message = "With enhanced_monitoring_seconds: 0, the database must have no Enhanced Monitoring and no monitoring role."
  }
  assert {
    condition     = aws_db_instance.this.database_insights_mode == "standard" && toset(aws_db_instance.this.enabled_cloudwatch_logs_exports) == toset(["postgresql", "upgrade"])
    error_message = "Development's database must also use Database Insights Standard mode and export its logs."
  }
}

# Design, Database: connection budget. At most max_tasks tasks, twice that during a
# deployment, each with a pool of 5.
run "too_many_tasks_for_the_instance_class" {
  command = plan

  variables {
    environment = "dev"
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.dev, {
      gateway = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.dev.gateway, { max_tasks = 9 })
    })
  }

  # (9 × 2) × 5 = 90, more than db.t4g.micro's 80.
  expect_failures = [aws_db_instance.this]

  assert {
    condition     = local.connections_needed == 90 && local.connections_available == 80
    error_message = "The budget must count (max_tasks × 2) × 5 connections against db.t4g.micro's 80."
  }
}

run "tasks_at_the_instance_class_limit" {
  command = plan

  variables {
    environment = "dev"
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.dev, {
      gateway = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.dev.gateway, { max_tasks = 8 })
    })
  }

  # (8 × 2) × 5 = 80, exactly db.t4g.micro's 80, plans.
  assert {
    condition     = aws_db_instance.this.instance_class == "db.t4g.micro"
    error_message = "max_tasks 8 on db.t4g.micro needs 80 connections, which fits."
  }
}

run "instance_class_not_in_the_table" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, {
      database = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod.database, { instance_class = "db.r8g.large" })
    })
  }

  # The module can't check a class it has no connection limit for.
  expect_failures = [aws_db_instance.this]
}
