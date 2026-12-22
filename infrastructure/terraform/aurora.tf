############################################################
# Aurora PostgreSQL (Serverless v2)
#
# One cluster, one database per service (created by the db-init task).
# The master password is generated here and stored in Secrets Manager.
#
# Why not manage_master_user_password: RDS then rotates the password every 7 days.
# The services read DB_PASSWORD only at container start, so after a rotation every new
# connection (Hikari recycles them every 30 min) would fail until the tasks are restarted.
# Rotate deliberately instead: change the secret, then force a new ECS deployment.
#
# All services currently use the master user; per-service users with access
# to a single database are a recommended hardening step.
############################################################

resource "random_password" "db_master" {
  length  = 32
  special = false # avoids characters that need escaping in JDBC URLs and shells
}

resource "aws_secretsmanager_secret" "db_master" {
  name                    = "${var.project}/${var.environment}/aurora/master"
  description             = "Aurora master user (used by the services and the db-init task)"
  recovery_window_in_days = var.protect_data ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "db_master" {
  secret_id = aws_secretsmanager_secret.db_master.id
  secret_string = jsonencode({
    username = "payments_admin"
    password = random_password.db_master.result
  })
}

resource "aws_db_subnet_group" "aurora" {
  name       = "${local.name}-aurora"
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_rds_cluster" "this" {
  cluster_identifier = "${local.name}-aurora"
  engine             = "aurora-postgresql"
  engine_version     = var.aurora_engine_version
  engine_mode        = "provisioned" # required for Serverless v2

  master_username = "payments_admin"
  master_password = random_password.db_master.result

  db_subnet_group_name   = aws_db_subnet_group.aurora.name
  vpc_security_group_ids = [aws_security_group.aurora.id]

  storage_encrypted       = true
  backup_retention_period = var.aurora_backup_retention_days
  copy_tags_to_snapshot   = true

  deletion_protection       = var.protect_data
  skip_final_snapshot       = !var.protect_data
  final_snapshot_identifier = var.protect_data ? "${local.name}-aurora-final" : null

  serverlessv2_scaling_configuration {
    min_capacity = var.aurora_min_acu
    max_capacity = var.aurora_max_acu
  }

  # RDS Data API: lets the AWS console "Query editor" run SQL over HTTPS (Aurora stays private).
  # Access is controlled by IAM (rds-data:* + read access to the db secret).
  enable_http_endpoint = var.aurora_enable_data_api

  # AWS applies minor upgrades automatically; without this the next plan would try to
  # "downgrade" back to the version in terraform.tfvars, which RDS rejects.
  lifecycle {
    ignore_changes = [engine_version]
  }
}

resource "aws_rds_cluster_instance" "this" {
  count = var.aurora_instance_count

  identifier         = "${local.name}-aurora-${count.index}"
  cluster_identifier = aws_rds_cluster.this.id
  instance_class     = "db.serverless"
  engine             = aws_rds_cluster.this.engine
  engine_version     = aws_rds_cluster.this.engine_version

  lifecycle {
    ignore_changes = [engine_version]
  }
}

locals {
  db_secret_arn = aws_secretsmanager_secret.db_master.arn
}
