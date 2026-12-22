############################################################
# General
############################################################
variable "project" {
  description = "Name prefix for all resources."
  type        = string
  default     = "payments"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)."
  type        = string
  default     = "dev"
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "ap-south-1"
}

variable "protect_data" {
  description = <<-EOT
    true  = Aurora deletion protection + final snapshot, secrets keep a 30-day recovery window,
            ECR repositories refuse to be deleted while they contain images.
    false = everything can be destroyed with `terraform destroy` (dev default).
  EOT
  type        = bool
  default     = false
}

############################################################
# Network
############################################################
variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "az_count" {
  description = "Number of Availability Zones to span (2 or 3)."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "az_count must be 2 or 3."
  }
}

variable "single_nat_gateway" {
  description = "One shared NAT gateway (cheap, dev) instead of one per AZ (resilient, prod)."
  type        = bool
  default     = true
}

############################################################
# Edge (ALB) and authentication
############################################################
variable "alb_ingress_cidrs" {
  description = "CIDR blocks allowed to reach the public ALB."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "certificate_arn" {
  description = "ACM certificate ARN. When set, the ALB serves HTTPS on 443 and redirects HTTP to it. Leave empty for HTTP only (dev)."
  type        = string
  default     = ""
}

variable "oidc_issuer_uri" {
  description = "Only used when deploy_keycloak = false: expected `iss` claim of the JWTs the gateway accepts (external Keycloak, or Cognito https://cognito-idp.<region>.amazonaws.com/<pool-id>)."
  type        = string
  default     = ""
}

variable "oidc_jwk_set_uri" {
  description = "Only used when deploy_keycloak = false: JWKS URL the gateway uses to verify JWT signatures."
  type        = string
  default     = ""
}

variable "public_hostname" {
  description = "DNS name clients use (e.g. api.example.com), pointed at the ALB and covered by certificate_arn. Empty = use the ALB DNS name. Keycloak puts this URL in the token `iss` claim."
  type        = string
  default     = ""
}

############################################################
# Keycloak
############################################################
variable "deploy_keycloak" {
  description = "Run Keycloak on ECS as the identity provider. false = use an external provider via oidc_issuer_uri / oidc_jwk_set_uri."
  type        = bool
  default     = true
}

variable "keycloak_image" {
  description = "Keycloak image. Keep the major version in sync with docker-compose.yml."
  type        = string
  default     = "quay.io/keycloak/keycloak:24.0"
}

variable "keycloak_cpu" {
  type    = number
  default = 1024
}

variable "keycloak_memory" {
  type    = number
  default = 2048
}

############################################################
# Containers
############################################################
variable "image_tag" {
  description = "Image tag to deploy for every service."
  type        = string
  default     = "latest"
}

variable "image_tag_mutability" {
  description = "ECR tag mutability. Use IMMUTABLE with unique tags (e.g. git SHA) for production."
  type        = string
  default     = "MUTABLE"

  validation {
    condition     = contains(["MUTABLE", "IMMUTABLE"], var.image_tag_mutability)
    error_message = "image_tag_mutability must be MUTABLE or IMMUTABLE."
  }
}

variable "cpu_architecture" {
  description = "Fargate CPU architecture. Must match the architecture the images were built for."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "cpu_architecture must be X86_64 or ARM64."
  }
}

variable "deploy_services" {
  description = "false = create all infrastructure with 0 running tasks (images do not exist in ECR yet). Set true after pushing images."
  type        = bool
  default     = false
}

variable "desired_count" {
  description = "Tasks per service when deploy_services = true. The outbox publishers lock rows (FOR UPDATE SKIP LOCKED), so values above 1 are safe."
  type        = number
  default     = 1
}

variable "task_cpu" {
  description = "Fargate task CPU units."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Fargate task memory (MiB)."
  type        = number
  default     = 1024
}

variable "log_retention_days" {
  type    = number
  default = 30
}

############################################################
# Aurora PostgreSQL
############################################################
variable "aurora_engine_version" {
  description = <<-EOT
    Aurora PostgreSQL version to create, e.g. "16.8". Must be one your region offers:
      aws rds describe-db-engine-versions --engine aurora-postgresql --region <region> --query "DBEngineVersions[?starts_with(EngineVersion,'16.')].EngineVersion" --output text
    Pick the highest 16.x listed (16 matches the postgres:16 image used locally).
  EOT
  type        = string

  validation {
    condition     = can(regex("^16\\.[0-9]+$", var.aurora_engine_version))
    error_message = "aurora_engine_version must be a 16.x version such as \"16.8\" (see the variable description for how to list them)."
  }
}

variable "aurora_enable_data_api" {
  description = "Enable the RDS Data API so tables can be browsed with the console Query editor. Any IAM principal with rds-data and secret access can then run SQL."
  type        = bool
  default     = true
}

variable "aurora_min_acu" {
  type    = number
  default = 0.5
}

variable "aurora_max_acu" {
  type    = number
  default = 2
}

variable "aurora_instance_count" {
  description = "1 for dev. 2 or more puts a reader in another AZ for failover."
  type        = number
  default     = 1
}

variable "aurora_backup_retention_days" {
  type    = number
  default = 7
}

############################################################
# MSK (Kafka)
############################################################
variable "msk_kafka_version" {
  description = "MSK Kafka version. 3.6.0 and older are rejected for standard broker types. Check availability with: aws kafka list-kafka-versions"
  type        = string
  default     = "3.9.x"
}

variable "msk_instance_type" {
  type    = string
  default = "kafka.t3.small"
}

variable "msk_broker_count" {
  description = "Must be a multiple of az_count."
  type        = number
  default     = 2
}

variable "msk_volume_size_gb" {
  type    = number
  default = 20
}
