############################################################
# ECS on Fargate
#
# Same runtime contract as docker-compose.yml: identical environment variable
# names (DB_*, KAFKA_BOOTSTRAP_SERVERS, *_SERVICE_URL), with hostnames coming
# from Aurora, MSK and Cloud Map instead of compose service names.
############################################################

resource "aws_ecs_cluster" "this" {
  name = local.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}

# Private DNS: account-service.payments.local etc. (replaces compose service names).
resource "aws_service_discovery_private_dns_namespace" "this" {
  name = local.namespace
  vpc  = aws_vpc.this.id
}

resource "aws_service_discovery_service" "service" {
  for_each = local.service_ports

  name = each.key

  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this.id
    routing_policy = "MULTIVALUE"

    dns_records {
      type = "A"
      ttl  = 10
    }
  }

  health_check_custom_config {
    failure_threshold = 1
  }
}

resource "aws_cloudwatch_log_group" "service" {
  for_each = local.service_ports

  name              = "/ecs/${local.name}/${each.key}"
  retention_in_days = var.log_retention_days
}

locals {
  service_url = {
    for s, port in local.service_ports : s => "http://${s}.${local.namespace}:${port}"
  }

  db_env = tomap({
    DB_HOST = aws_rds_cluster.this.endpoint
    DB_PORT = "5432"
  })

  db_secrets = tomap({
    DB_USER     = "${local.db_secret_arn}:username::"
    DB_PASSWORD = "${local.db_secret_arn}:password::"
  })

  kafka_env = tomap({
    KAFKA_BOOTSTRAP_SERVERS = aws_msk_cluster.this.bootstrap_brokers
  })

  extra_env = {
    "payment-service" = tomap({
      ACCOUNT_SERVICE_URL = local.service_url["account-service"]
      FRAUD_SERVICE_URL   = local.service_url["fraud-service"]
    })
    "api-gateway-service" = tomap({
      ACCOUNT_SERVICE_URL             = local.service_url["account-service"]
      PAYMENT_SERVICE_URL             = local.service_url["payment-service"]
      FRAUD_SERVICE_URL               = local.service_url["fraud-service"]
      NOTIFICATION_SERVICE_URL        = local.service_url["notification-service"]
      TRANSACTION_HISTORY_SERVICE_URL = local.service_url["transaction-history-service"]
      KEYCLOAK_ISSUER_URI             = local.oidc_issuer_uri
      KEYCLOAK_JWK_SET_URI            = local.oidc_jwk_set_uri
      # Public ALB: expose only the health check, without component details.
      MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE = "health"
      MANAGEMENT_ENDPOINT_HEALTH_SHOW_DETAILS   = "never"
    })
  }

  extra_secrets = {
    "api-gateway-service" = tomap({
      JWT_SECRET = aws_secretsmanager_secret.jwt.arn
    })
  }

  container_env = {
    for s in keys(local.service_ports) : s => merge(
      { JAVA_TOOL_OPTIONS = "-XX:MaxRAMPercentage=75.0" },
      contains(local.db_services, s) ? merge(local.db_env, { DB_NAME = local.db_names[s] }) : tomap({}),
      contains(local.kafka_services, s) ? local.kafka_env : tomap({}),
      lookup(local.extra_env, s, tomap({}))
    )
  }

  container_secrets = {
    for s in keys(local.service_ports) : s => merge(
      contains(local.db_services, s) ? local.db_secrets : tomap({}),
      lookup(local.extra_secrets, s, tomap({}))
    )
  }
}

resource "aws_ecs_task_definition" "service" {
  for_each = local.service_ports

  family                   = "${local.name}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = each.key
    image     = "${aws_ecr_repository.service[each.key].repository_url}:${var.image_tag}"
    essential = true

    portMappings = [{ containerPort = each.value, protocol = "tcp" }]

    environment = [for k, v in local.container_env[each.key] : { name = k, value = v }]
    secrets     = [for k, v in local.container_secrets[each.key] : { name = k, valueFrom = v }]

    # ECS ignores the Dockerfile HEALTHCHECK, so it is repeated here.
    healthCheck = {
      command     = ["CMD-SHELL", "wget --no-verbose --tries=1 --spider http://localhost:${each.value}/actuator/health || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 90
    }

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.service[each.key].name
        awslogs-region        = var.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}

resource "aws_ecs_service" "service" {
  for_each = local.service_ports

  name            = each.key
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.service[each.key].arn
  launch_type     = "FARGATE"
  desired_count   = var.deploy_services ? var.desired_count : 0

  health_check_grace_period_seconds = each.key == local.gateway ? 120 : null
  enable_execute_command            = false

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.service[each.key].id]
    assign_public_ip = false
  }

  service_registries {
    registry_arn = aws_service_discovery_service.service[each.key].arn
  }

  dynamic "load_balancer" {
    for_each = each.key == local.gateway ? [1] : []
    content {
      target_group_arn = aws_lb_target_group.gateway.arn
      container_name   = each.key
      container_port   = each.value
    }
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_lb_listener.http]
}

############################################################
# One-off task: create the per-service databases in Aurora.
# Terraform cannot do this itself because the cluster is only reachable from
# inside the VPC. Run it once after `terraform apply` (see output db_init_command).
# It is idempotent: databases that already exist are skipped.
############################################################
resource "aws_cloudwatch_log_group" "db_init" {
  name              = "/ecs/${local.name}/db-init"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_task_definition" "db_init" {
  family                   = "${local.name}-db-init"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "db-init"
    image     = "postgres:16-alpine"
    essential = true

    command = ["sh", "-c", join(" ", [
      "set -e;",
      "for db in ${join(" ", local.databases)}; do",
      "if psql -d postgres -tAc \"SELECT 1 FROM pg_database WHERE datname='$db'\" | grep -q 1;",
      "then echo \"exists: $db\";",
      "else psql -d postgres -c \"CREATE DATABASE $db\" && echo \"created: $db\"; fi;",
      "done"
    ])]

    environment = [
      { name = "PGHOST", value = aws_rds_cluster.this.endpoint },
      { name = "PGPORT", value = "5432" },
      { name = "PGSSLMODE", value = "require" },
    ]
    secrets = [
      { name = "PGUSER", valueFrom = "${local.db_secret_arn}:username::" },
      { name = "PGPASSWORD", valueFrom = "${local.db_secret_arn}:password::" },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.db_init.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}
