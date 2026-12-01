# The environment's database (design: Database): PostgreSQL in the data subnets, reachable
# only from this environment's tasks, encrypted with its key.

# The master password. Ephemeral, so it never enters Terraform state, sent with
# password_wo, and written to the db-password secret (secrets.tf). Letters and digits only: the gateway reads it from an environment variable
# into gateway.yaml, where some punctuation would need quoting. 40 characters is about 238
# bits.
ephemeral "random_password" "db" {
  length  = 40
  special = false
}

# Named by its family, so a major version upgrade creates a new group before the old one
# is removed.
resource "aws_db_parameter_group" "this" {
  name   = "${local.name}-postgres${local.database.engine_major_version}"
  family = "postgres${local.database.engine_major_version}"

  # Requirement 4.3: TLS only. Already PostgreSQL 18's default; set so it can't change
  # with AWS's defaults. pending-reboot works whether RDS treats it as static or dynamic,
  # and the group exists before the instance, so the value applies from the start.
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  # Queries slower than 1 s are logged. The statement text is logged, not its results.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }

  tags = { Name = "${local.name}-postgres${local.database.engine_major_version}" }

  lifecycle {
    create_before_destroy = true
  }
}

# The instance classes this design names: each one's memory, and its approximate
# max_connections. PostgreSQL's default max_connections is
# LEAST(DBInstanceClassMemory/9531392, 5000), where DBInstanceClassMemory is the class's
# memory less what RDS reserves, so these are conservative approximations. A class not
# listed stops the plan until it's added. The connection and memory alarms
# (monitoring.tf) take their thresholds from here too.
locals {
  instance_classes = {
    "db.t4g.micro"  = { memory_gib = 1, max_connections = 80 }
    "db.t4g.small"  = { memory_gib = 2, max_connections = 180 }
    "db.t4g.medium" = { memory_gib = 4, max_connections = 400 }
    "db.m7g.large"  = { memory_gib = 8, max_connections = 800 }
  }
  instance_class = lookup(local.instance_classes, local.database.instance_class, { memory_gib = 0, max_connections = 0 })

  # Design, Database: connection budget. Each task holds a pool of up to 5 connections,
  # and a deployment can run twice max_tasks while old and new tasks overlap
  # (maximum_percent 200).
  connections_per_task  = 5
  connections_needed    = local.max_tasks * 2 * local.connections_per_task
  connections_available = local.instance_class.max_connections
}

resource "aws_db_subnet_group" "this" {
  name       = local.name
  subnet_ids = var.network.data_subnet_ids

  tags = { Name = local.name }
}

resource "aws_db_instance" "this" {
  identifier = local.db_identifier

  engine                     = "postgres"
  engine_version             = local.database.engine_major_version
  auto_minor_version_upgrade = true
  parameter_group_name       = aws_db_parameter_group.this.name

  instance_class        = local.database.instance_class
  multi_az              = local.database.multi_az
  storage_type          = "gp3"
  allocated_storage     = local.database.allocated_storage_gib
  max_allocated_storage = local.database.max_allocated_storage_gib

  db_subnet_group_name   = aws_db_subnet_group.this.name
  publicly_accessible    = false
  vpc_security_group_ids = [aws_security_group.database.id]

  storage_encrypted         = true
  kms_key_id                = local.kms_key_arn
  deletion_protection       = true
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.db_identifier}-final"
  copy_tags_to_snapshot     = true

  backup_retention_period = local.database.backup_retention_days
  backup_window           = "05:00-06:00"
  maintenance_window      = local.database.maintenance_window

  db_name             = "claude_gateway"
  username            = "gateway"
  password_wo         = ephemeral.random_password.db.result
  password_wo_version = local.database.credential_generation

  # Database Insights Standard mode: the free 7 days of Performance Insights.
  database_insights_mode                = "standard"
  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  performance_insights_kms_key_id       = local.kms_key_arn

  enabled_cloudwatch_logs_exports = keys(aws_cloudwatch_log_group.database)

  # 0 turns Enhanced Monitoring off (Development).
  monitoring_interval = local.database.enhanced_monitoring_seconds
  monitoring_role_arn = local.database.enhanced_monitoring_seconds > 0 ? aws_iam_role.rds_monitoring[0].arn : null

  tags = { Name = local.db_identifier }

  lifecycle {
    precondition {
      condition     = local.connections_needed <= local.connections_available
      error_message = "${local.env_path}.gateway.max_tasks (${local.max_tasks}) needs up to ${local.connections_needed} database connections during a deployment, more than ${local.env_path}.database.instance_class (${local.database.instance_class}) allows (${local.connections_available}; 0 means the class isn't in instance_classes in rds.tf). Lower max_tasks or choose a larger class."
    }
  }
}

# The log groups RDS exports to. Created before the instance, so RDS doesn't create them
# itself with no retention and no key.
resource "aws_cloudwatch_log_group" "database" {
  for_each = toset(["postgresql", "upgrade"])

  name              = "/aws/rds/instance/${local.db_identifier}/${each.key}"
  retention_in_days = local.log_retention_days
  kms_key_id        = local.kms_key_arn

  tags = { Name = "/aws/rds/instance/${local.db_identifier}/${each.key}" }
}

# Enhanced Monitoring's role, only while it's on. Only RDS monitoring in this account can
# assume it.
resource "aws_iam_role" "rds_monitoring" {
  count = local.database.enhanced_monitoring_seconds > 0 ? 1 : 0

  name = "${local.name}-rds-monitoring"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "monitoring.rds.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account_id } }
    }]
  })

  tags = { Name = "${local.name}-rds-monitoring" }
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  count = length(aws_iam_role.rds_monitoring)

  role       = aws_iam_role.rds_monitoring[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}
