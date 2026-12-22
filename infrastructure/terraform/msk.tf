############################################################
# MSK (provisioned Kafka)
#
# Provisioned rather than Serverless on purpose: MSK Serverless only accepts
# SASL/IAM clients, and the services have no IAM auth library today.
#
# client_broker = TLS_PLAINTEXT exposes both 9092 (plaintext) and 9094 (TLS).
# The services use 9092 because the current code builds some Kafka client
# configs by hand and does not pass security.protocol through. Access is
# limited to the service security groups inside private subnets. Moving to
# TLS-only is a recommended hardening step (see README).
############################################################

locals {
  msk_replication = min(var.msk_broker_count, 3)
  msk_min_isr     = max(1, local.msk_replication - 1)
}

resource "aws_msk_configuration" "this" {
  name           = "${local.name}-kafka"
  kafka_versions = [var.msk_kafka_version]

  # The services rely on topics being created on first use (as in docker-compose).
  server_properties = <<-EOT
    auto.create.topics.enable=true
    default.replication.factor=${local.msk_replication}
    min.insync.replicas=${local.msk_min_isr}
    offsets.topic.replication.factor=${local.msk_replication}
    delete.topic.enable=true
  EOT
}

resource "aws_cloudwatch_log_group" "msk" {
  name              = "/aws/msk/${local.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_msk_cluster" "this" {
  cluster_name           = "${local.name}-kafka"
  kafka_version          = var.msk_kafka_version
  number_of_broker_nodes = var.msk_broker_count

  broker_node_group_info {
    instance_type   = var.msk_instance_type
    client_subnets  = aws_subnet.private[*].id
    security_groups = [aws_security_group.msk.id]

    storage_info {
      ebs_storage_info {
        volume_size = var.msk_volume_size_gb
      }
    }
  }

  configuration_info {
    arn      = aws_msk_configuration.this.arn
    revision = aws_msk_configuration.this.latest_revision
  }

  encryption_info {
    encryption_in_transit {
      client_broker = "TLS_PLAINTEXT"
      in_cluster    = true
    }
  }

  logging_info {
    broker_logs {
      cloudwatch_logs {
        enabled   = true
        log_group = aws_cloudwatch_log_group.msk.name
      }
    }
  }

  lifecycle {
    precondition {
      condition     = var.msk_broker_count % var.az_count == 0
      error_message = "msk_broker_count must be a multiple of az_count."
    }
  }
}
