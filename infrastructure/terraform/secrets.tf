############################################################
# Secrets Manager
#
# - Database credentials: created and rotated-capable by RDS (aurora.tf).
# - JWT signing secret for the gateway: generated here, so the value committed
#   in api-gateway-service/application.yml is never used in AWS.
# Secret values reach the containers through the ECS `secrets` mechanism and
# never appear in the task definition.
############################################################

resource "random_password" "jwt" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "jwt" {
  name                    = "${var.project}/${var.environment}/gateway/jwt-secret"
  description             = "HMAC secret used by api-gateway-service"
  recovery_window_in_days = var.protect_data ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "jwt" {
  secret_id     = aws_secretsmanager_secret.jwt.id
  secret_string = random_password.jwt.result
}
