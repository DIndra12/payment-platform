############################################################
# Our Bank web UI (static nginx) behind the public ALB, plus its DNS record.
# Build and push the image from payment-ui/ before applying the service.
############################################################

variable "dns_zone_name" {
  description = "Existing public Route 53 zone that holds public_hostname. Empty = do not manage DNS."
  type        = string
  default     = ""
}

resource "aws_ecr_repository" "web_ui" {
  name         = "${var.project}/web-ui"
  force_delete = !var.protect_data

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_cloudwatch_log_group" "web_ui" {
  name              = "/ecs/${local.name}/web-ui"
  retention_in_days = var.log_retention_days
}

resource "aws_security_group" "web_ui" {
  name        = "${local.name}-web-ui"
  description = "Web UI tasks"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "web_ui_from_alb" {
  security_group_id            = aws_security_group.web_ui.id
  description                  = "From ALB"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.alb.id
}

resource "aws_vpc_security_group_egress_rule" "web_ui_https" {
  security_group_id = aws_security_group.web_ui.id
  description       = "Image pull and logs"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_web_ui" {
  security_group_id            = aws_security_group.alb.id
  description                  = "ALB to web UI tasks"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.web_ui.id
}

resource "aws_lb_target_group" "web_ui" {
  name        = "${local.name}-web-ui"
  vpc_id      = aws_vpc.this.id
  port        = 80
  protocol    = "HTTP"
  target_type = "ip"

  deregistration_delay = 30

  health_check {
    path    = "/"
    matcher = "200"
  }
}

# Only the page paths go to the UI; /api, /actuator and Keycloak keep their routing.
resource "aws_lb_listener_rule" "web_ui" {
  listener_arn = local.public_listener_arn
  priority     = 50

  condition {
    path_pattern {
      values = ["/", "/pay", "/index.html", "/bank.html"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web_ui.arn
  }
}

resource "aws_ecs_task_definition" "web_ui" {
  family                   = "${local.name}-web-ui"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name         = "web-ui"
    image        = "${aws_ecr_repository.web_ui.repository_url}:${var.image_tag}"
    essential    = true
    portMappings = [{ containerPort = 80, protocol = "tcp" }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.web_ui.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}

resource "aws_ecs_service" "web_ui" {
  name            = "web-ui"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.web_ui.arn
  launch_type     = "FARGATE"
  desired_count   = var.deploy_services ? 1 : 0

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.web_ui.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.web_ui.arn
    container_name   = "web-ui"
    container_port   = 80
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_lb_listener_rule.web_ui]
}

data "aws_route53_zone" "public" {
  count = var.dns_zone_name != "" ? 1 : 0
  name  = var.dns_zone_name
}

resource "aws_route53_record" "public" {
  count = var.dns_zone_name != "" ? 1 : 0

  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = var.public_hostname
  type    = "A"

  alias {
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
    evaluate_target_health = true
  }
}
