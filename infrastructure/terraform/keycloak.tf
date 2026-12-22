############################################################
# Keycloak on ECS Fargate (the identity provider for the gateway)
#
#   Clients  -> ALB /realms/payment-platform/*  -> Keycloak   (login, token, JWKS)
#   Gateway  -> keycloak.<namespace>:8080       -> Keycloak   (JWKS, inside the VPC)
#
# - Production mode (`start`), database `keycloak` on the shared Aurora cluster.
# - TLS terminates at the ALB; Keycloak serves HTTP inside the VPC and trusts the
#   ALB's X-Forwarded-* headers.
# - The ALB exposes only /realms/* and /resources/*. The admin console (/admin) and
#   the master realm are not reachable from the internet. Administer Keycloak with the
#   keycloak-init task (or a temporary bastion), not through the ALB.
# - Single instance with a local cache: Keycloak's default clustering (JGroups) does not
#   discover peers on Fargate. Sessions are lost on restart, tokens stay valid until expiry.
############################################################

locals {
  keycloak_port  = 8080
  keycloak_realm = "payment-platform"

  public_base_url = var.public_hostname != "" ? "https://${var.public_hostname}" : "${local.https ? "https" : "http"}://${aws_lb.this.dns_name}"

  keycloak_internal_url = "http://keycloak.${local.namespace}:${local.keycloak_port}"

  # What the gateway validates. Tokens carry the public URL as `iss`; keys are fetched internally.
  oidc_issuer_uri  = var.deploy_keycloak ? "${local.public_base_url}/realms/${local.keycloak_realm}" : var.oidc_issuer_uri
  oidc_jwk_set_uri = var.deploy_keycloak ? "${local.keycloak_internal_url}/realms/${local.keycloak_realm}/protocol/openid-connect/certs" : var.oidc_jwk_set_uri

  keycloak_count = var.deploy_keycloak ? 1 : 0
}

check "external_oidc_configured" {
  assert {
    condition     = var.deploy_keycloak || (var.oidc_issuer_uri != "" && var.oidc_jwk_set_uri != "")
    error_message = "Set oidc_issuer_uri and oidc_jwk_set_uri when deploy_keycloak = false."
  }
}

############################################################
# Secrets
############################################################
resource "random_password" "keycloak_admin" {
  count   = local.keycloak_count
  length  = 32
  special = false
}

resource "random_password" "keycloak_test_users" {
  count   = local.keycloak_count
  length  = 24
  special = false
}

resource "aws_secretsmanager_secret" "keycloak_admin" {
  count = local.keycloak_count

  name                    = "${var.project}/${var.environment}/keycloak/admin"
  description             = "Keycloak bootstrap admin (master realm). Not reachable from the internet."
  recovery_window_in_days = var.protect_data ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "keycloak_admin" {
  count = local.keycloak_count

  secret_id = aws_secretsmanager_secret.keycloak_admin[0].id
  secret_string = jsonencode({
    username = "kcadmin"
    password = random_password.keycloak_admin[0].result
  })
}

resource "aws_secretsmanager_secret" "keycloak_test_users" {
  count = local.keycloak_count

  name                    = "${var.project}/${var.environment}/keycloak/test-user-password"
  description             = "Password of the test users created by keycloak-init (test-user, admin-user, support-user)."
  recovery_window_in_days = var.protect_data ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "keycloak_test_users" {
  count = local.keycloak_count

  secret_id     = aws_secretsmanager_secret.keycloak_test_users[0].id
  secret_string = random_password.keycloak_test_users[0].result
}

############################################################
# Network
############################################################
resource "aws_security_group" "keycloak" {
  count = local.keycloak_count

  name        = "${local.name}-keycloak"
  description = "Keycloak tasks"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_egress_rule" "keycloak_all" {
  count = local.keycloak_count

  security_group_id = aws_security_group.keycloak[0].id
  description       = "All outbound (image pull, Aurora)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "keycloak_from" {
  for_each = var.deploy_keycloak ? {
    alb           = aws_security_group.alb.id
    gateway       = aws_security_group.service[local.gateway].id
    keycloak-init = aws_security_group.keycloak_init[0].id
  } : {}

  security_group_id            = aws_security_group.keycloak[0].id
  description                  = "Keycloak HTTP from ${each.key}"
  ip_protocol                  = "tcp"
  from_port                    = local.keycloak_port
  to_port                      = local.keycloak_port
  referenced_security_group_id = each.value
}

resource "aws_vpc_security_group_egress_rule" "alb_to_keycloak" {
  count = local.keycloak_count

  security_group_id            = aws_security_group.alb.id
  description                  = "ALB to Keycloak tasks"
  ip_protocol                  = "tcp"
  from_port                    = local.keycloak_port
  to_port                      = local.keycloak_port
  referenced_security_group_id = aws_security_group.keycloak[0].id
}

resource "aws_vpc_security_group_ingress_rule" "aurora_from_keycloak" {
  count = local.keycloak_count

  security_group_id            = aws_security_group.aurora.id
  description                  = "Postgres from keycloak"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.keycloak[0].id
}

# One-off task that creates the realm, client, roles and test users.
resource "aws_security_group" "keycloak_init" {
  count = local.keycloak_count

  name        = "${local.name}-keycloak-init"
  description = "One-off Keycloak realm bootstrap task"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_egress_rule" "keycloak_init_all" {
  count = local.keycloak_count

  security_group_id = aws_security_group.keycloak_init[0].id
  description       = "All outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

############################################################
# Load balancer routing
############################################################
resource "aws_lb_target_group" "keycloak" {
  count = local.keycloak_count

  name        = "${local.name}-keycloak"
  vpc_id      = aws_vpc.this.id
  port        = local.keycloak_port
  protocol    = "HTTP"
  target_type = "ip"

  deregistration_delay = 30

  health_check {
    path                = "/health/ready"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 5
  }
}

locals {
  public_listener_arn = local.https ? aws_lb_listener.https[0].arn : aws_lb_listener.http.arn
}

# Evaluated before the allow rule: keep the master realm (admin login) off the internet.
resource "aws_lb_listener_rule" "keycloak_block_master" {
  count = local.keycloak_count

  listener_arn = local.public_listener_arn
  priority     = 10

  condition {
    path_pattern {
      values = ["/realms/master", "/realms/master/*"]
    }
  }

  action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Forbidden"
      status_code  = "403"
    }
  }
}

resource "aws_lb_listener_rule" "keycloak" {
  count = local.keycloak_count

  listener_arn = local.public_listener_arn
  priority     = 20

  condition {
    path_pattern {
      values = ["/realms/*", "/resources/*"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.keycloak[0].arn
  }
}

############################################################
# Service discovery, logs, task definition, service
############################################################
resource "aws_service_discovery_service" "keycloak" {
  count = local.keycloak_count

  name = "keycloak"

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

resource "aws_cloudwatch_log_group" "keycloak" {
  count = local.keycloak_count

  name              = "/ecs/${local.name}/keycloak"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_task_definition" "keycloak" {
  count = local.keycloak_count

  family                   = "${local.name}-keycloak"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.keycloak_cpu
  memory                   = var.keycloak_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  # The upstream image is multi-arch, so either value works.
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "keycloak"
    image     = var.keycloak_image
    essential = true
    command   = ["start"]

    portMappings = [{ containerPort = local.keycloak_port, protocol = "tcp" }]

    environment = [
      { name = "KC_DB", value = "postgres" },
      { name = "KC_DB_URL", value = "jdbc:postgresql://${aws_rds_cluster.this.endpoint}:5432/keycloak?sslmode=require" },
      { name = "KC_HOSTNAME_URL", value = local.public_base_url },
      { name = "KC_HOSTNAME_STRICT_HTTPS", value = tostring(startswith(local.public_base_url, "https://")) },
      { name = "KC_HTTP_ENABLED", value = "true" },
      { name = "KC_PROXY_HEADERS", value = "xforwarded" },
      { name = "KC_HEALTH_ENABLED", value = "true" },
      { name = "KC_CACHE", value = "local" },
      { name = "JAVA_OPTS_APPEND", value = "-XX:MaxRAMPercentage=70.0" },
    ]

    secrets = [
      { name = "KC_DB_USERNAME", valueFrom = "${local.db_secret_arn}:username::" },
      { name = "KC_DB_PASSWORD", valueFrom = "${local.db_secret_arn}:password::" },
      { name = "KEYCLOAK_ADMIN", valueFrom = "${aws_secretsmanager_secret.keycloak_admin[0].arn}:username::" },
      { name = "KEYCLOAK_ADMIN_PASSWORD", valueFrom = "${aws_secretsmanager_secret.keycloak_admin[0].arn}:password::" },
    ]

    # The image has no curl/wget; probe /health/ready with bash only (same as docker-compose.yml).
    healthCheck = {
      command     = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health/ready HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n' >&3 && read -r status <&3 && [[ $status == *' 200 '* ]]"]
      interval    = 15
      timeout     = 5
      retries     = 5
      startPeriod = 180
    }

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.keycloak[0].name
        awslogs-region        = var.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}

resource "aws_ecs_service" "keycloak" {
  count = local.keycloak_count

  name            = "keycloak"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.keycloak[0].arn
  launch_type     = "FARGATE"
  # Started together with the application services: its database is created by db-init first.
  desired_count = var.deploy_services ? 1 : 0

  # Production-mode startup builds the server first, which takes a few minutes.
  health_check_grace_period_seconds = 300

  # Never run two copies (no clustering, see header).
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.keycloak[0].id]
    assign_public_ip = false
  }

  service_registries {
    registry_arn = aws_service_discovery_service.keycloak[0].arn
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.keycloak[0].arn
    container_name   = "keycloak"
    container_port   = local.keycloak_port
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_lb_listener_rule.keycloak]
}

############################################################
# One-off task: create realm, client, roles and test users.
# Runs infrastructure/keycloak/init-keycloak.sh (the same script docker-compose uses)
# against the internal Keycloak URL. Idempotent. See output keycloak_init_command.
############################################################
resource "aws_cloudwatch_log_group" "keycloak_init" {
  count = local.keycloak_count

  name              = "/ecs/${local.name}/keycloak-init"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_task_definition" "keycloak_init" {
  count = local.keycloak_count

  family                   = "${local.name}-keycloak-init"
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
    name      = "keycloak-init"
    image     = "curlimages/curl:8.10.1"
    essential = true

    # Fargate cannot mount repository files, so the script travels in an environment variable.
    entryPoint = ["/bin/sh", "-c"]
    command    = ["printf '%s' \"$INIT_SCRIPT\" > /tmp/init-keycloak.sh && sh /tmp/init-keycloak.sh"]

    environment = [
      { name = "INIT_SCRIPT", value = file("${path.module}/../keycloak/init-keycloak.sh") },
      { name = "KEYCLOAK_URL", value = local.keycloak_internal_url },
      { name = "REALM_SSL_REQUIRED", value = startswith(local.public_base_url, "https://") ? "external" : "none" },
    ]

    secrets = [
      { name = "KEYCLOAK_ADMIN", valueFrom = "${aws_secretsmanager_secret.keycloak_admin[0].arn}:username::" },
      { name = "KEYCLOAK_ADMIN_PASSWORD", valueFrom = "${aws_secretsmanager_secret.keycloak_admin[0].arn}:password::" },
      { name = "TEST_USER_PASSWORD", valueFrom = aws_secretsmanager_secret.keycloak_test_users[0].arn },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.keycloak_init[0].name
        awslogs-region        = var.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}
