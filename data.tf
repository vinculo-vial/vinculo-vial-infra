# PostgreSQL (una instancia, una base y un usuario por servicio) y RabbitMQ.

resource "random_password" "db_master" {
  length  = 32
  special = false
}

resource "random_password" "db" {
  for_each = toset(local.db_services)
  length   = 32
  special  = false
}

resource "aws_db_subnet_group" "main" {
  name       = local.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_instance" "main" {
  identifier     = local.name
  engine         = "postgres"
  engine_version = var.postgres_version
  instance_class = var.db_instance_class

  allocated_storage     = 20
  max_allocated_storage = 0 # sin autoescalado: el plan Free cubre 20 GB
  storage_type          = "gp2"
  storage_encrypted     = true

  username = "vv_admin"
  password = random_password.db_master.result

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az

  backup_retention_period    = var.db_backup_retention_days
  backup_window              = "06:00-07:00"
  maintenance_window         = "sun:07:30-sun:08:30"
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = !var.deletion_protection
  final_snapshot_identifier = var.deletion_protection ? "${local.name}-final" : null
}

resource "random_password" "mq" {
  length  = 32
  special = false
}

locals {
  mq_user = "vinculovial"
}

moved {
  from = aws_mq_broker.main
  to   = aws_mq_broker.main[0]
}

resource "aws_mq_broker" "main" {
  count = var.hibernate ? 0 : 1

  broker_name                = local.name
  engine_type                = "RabbitMQ"
  engine_version             = var.mq_engine_version
  host_instance_type         = var.mq_instance_type
  deployment_mode            = "SINGLE_INSTANCE"
  publicly_accessible        = false
  subnet_ids                 = [aws_subnet.private[0].id]
  security_groups            = [aws_security_group.mq.id]
  auto_minor_version_upgrade = true

  user {
    username = local.mq_user
    password = random_password.mq.result
  }

  maintenance_window_start_time {
    day_of_week = "SUNDAY"
    time_of_day = "07:30"
    time_zone   = "UTC"
  }
}
