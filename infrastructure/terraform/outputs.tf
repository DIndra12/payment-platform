output "alb_dns_name" {
  description = "Public entry point (the api-gateway-service)."
  value       = aws_lb.this.dns_name
}

output "ecr_repository_urls" {
  description = "Push each service image to its repository."
  value       = { for s, r in aws_ecr_repository.service : s => r.repository_url }
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "aurora_endpoint" {
  value = aws_rds_cluster.this.endpoint
}

output "aurora_master_secret_arn" {
  description = "Secrets Manager secret holding the Aurora master username and password."
  value       = local.db_secret_arn
}

output "msk_bootstrap_brokers" {
  description = "Plaintext bootstrap servers (port 9092), reachable only from inside the VPC."
  value       = aws_msk_cluster.this.bootstrap_brokers
}

output "ecr_login_command" {
  value = "aws ecr get-login-password --region ${var.region} | docker login --username AWS --password-stdin ${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com"
}

output "db_init_command" {
  description = "Run once after the first apply to create the service databases."
  value       = <<-EOT
    aws ecs run-task --region ${var.region} --cluster ${aws_ecs_cluster.this.name} --launch-type FARGATE --task-definition ${aws_ecs_task_definition.db_init.family} --network-configuration "awsvpcConfiguration={subnets=[${join(",", aws_subnet.private[*].id)}],securityGroups=[${aws_security_group.db_init.id}],assignPublicIp=DISABLED}"
  EOT
}

data "aws_caller_identity" "current" {}

output "public_base_url" {
  description = "Base URL for the API (/api/v1/...) and Keycloak (/realms/...)."
  value       = local.public_base_url
}

output "oidc_issuer_uri" {
  description = "Issuer the gateway expects in tokens."
  value       = local.oidc_issuer_uri
}

output "keycloak_token_url" {
  description = "Token endpoint for client_id=payment-api (password grant works, as locally)."
  value       = var.deploy_keycloak ? "${local.oidc_issuer_uri}/protocol/openid-connect/token" : null
}

output "keycloak_test_user_password_secret_arn" {
  description = "Secret holding the password of test-user / admin-user / support-user."
  value       = one(aws_secretsmanager_secret.keycloak_test_users[*].arn)
}

output "keycloak_init_command" {
  description = "Run once after Keycloak is healthy to create the realm, client, roles and test users."
  value = var.deploy_keycloak ? trimspace(<<-EOT
    aws ecs run-task --region ${var.region} --cluster ${aws_ecs_cluster.this.name} --launch-type FARGATE --task-definition ${aws_ecs_task_definition.keycloak_init[0].family} --network-configuration "awsvpcConfiguration={subnets=[${join(",", aws_subnet.private[*].id)}],securityGroups=[${aws_security_group.keycloak_init[0].id}],assignPublicIp=DISABLED}"
  EOT
  ) : null
}
