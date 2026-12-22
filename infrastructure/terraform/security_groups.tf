############################################################
# Security groups
#
#   Internet -> ALB -> api-gateway-service -> backend services
#   payment-service -> account-service, fraud-service
#   services -> Aurora (5432), MSK (9092)
#
# Only the gateway is reachable from the ALB. Backend services accept traffic
# only from the services listed in local.callers.
############################################################

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "Public ALB"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  for_each = toset(var.alb_ingress_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTP"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  for_each = local.https ? toset(var.alb_ingress_cidrs) : toset([])

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_egress_rule" "alb_to_gateway" {
  security_group_id            = aws_security_group.alb.id
  description                  = "ALB to gateway tasks"
  ip_protocol                  = "tcp"
  from_port                    = local.service_ports[local.gateway]
  to_port                      = local.service_ports[local.gateway]
  referenced_security_group_id = aws_security_group.service[local.gateway].id
}

resource "aws_security_group" "service" {
  for_each = local.service_ports

  name        = "${local.name}-${each.key}"
  description = "ECS tasks for ${each.key}"
  vpc_id      = aws_vpc.this.id
}

# Tasks need outbound access for ECR, CloudWatch, Secrets Manager (via NAT) and
# for calling the other services, Aurora and MSK inside the VPC.
resource "aws_vpc_security_group_egress_rule" "service_all" {
  for_each = aws_security_group.service

  security_group_id = each.value.id
  description       = "All outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "gateway_from_alb" {
  security_group_id            = aws_security_group.service[local.gateway].id
  description                  = "From ALB"
  ip_protocol                  = "tcp"
  from_port                    = local.service_ports[local.gateway]
  to_port                      = local.service_ports[local.gateway]
  referenced_security_group_id = aws_security_group.alb.id
}

resource "aws_vpc_security_group_ingress_rule" "service_from_caller" {
  for_each = local.caller_rules

  security_group_id            = aws_security_group.service[each.value.target].id
  description                  = "From ${each.value.source}"
  ip_protocol                  = "tcp"
  from_port                    = local.service_ports[each.value.target]
  to_port                      = local.service_ports[each.value.target]
  referenced_security_group_id = aws_security_group.service[each.value.source].id
}

# One-off task that creates the per-service databases (see ecs.tf).
resource "aws_security_group" "db_init" {
  name        = "${local.name}-db-init"
  description = "One-off database bootstrap task"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_egress_rule" "db_init_all" {
  security_group_id = aws_security_group.db_init.id
  description       = "All outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_security_group" "aurora" {
  name        = "${local.name}-aurora"
  description = "Aurora PostgreSQL"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "aurora_from_service" {
  for_each = merge(
    { for s in local.db_services : s => aws_security_group.service[s].id },
    { "db-init" = aws_security_group.db_init.id }
  )

  security_group_id            = aws_security_group.aurora.id
  description                  = "Postgres from ${each.key}"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = each.value
}

resource "aws_security_group" "msk" {
  name        = "${local.name}-msk"
  description = "MSK brokers"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "msk_from_service" {
  for_each = {
    for pair in setproduct(local.kafka_services, [9092, 9094]) :
    "${pair[0]}-${pair[1]}" => { service = pair[0], port = pair[1] }
  }

  security_group_id            = aws_security_group.msk.id
  description                  = "Kafka ${each.value.port} from ${each.value.service}"
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  referenced_security_group_id = aws_security_group.service[each.value.service].id
}

# Brokers talk to each other on the same ports.
resource "aws_vpc_security_group_ingress_rule" "msk_self" {
  security_group_id            = aws_security_group.msk.id
  description                  = "Broker to broker"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.msk.id
}

resource "aws_vpc_security_group_egress_rule" "msk_self" {
  security_group_id            = aws_security_group.msk.id
  description                  = "Broker to broker"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.msk.id
}
