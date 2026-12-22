locals {
  name      = "${var.project}-${var.environment}"
  namespace = "${var.project}.local" # Cloud Map private DNS zone, e.g. account-service.payments.local

  # Container ports, identical to the Dockerfiles / docker-compose.yml.
  service_ports = {
    "api-gateway-service"         = 8080
    "account-service"             = 8081
    "fraud-service"               = 8082
    "payment-service"             = 8083
    "notification-service"        = 8084
    "transaction-history-service" = 8085
  }

  gateway = "api-gateway-service"

  # Services that own a Postgres database / talk to Kafka.
  db_names = {
    "account-service"             = "account_db"
    "payment-service"             = "payment_db"
    "notification-service"        = "notification_db"
    "transaction-history-service" = "transaction_history_db"
  }
  db_services    = keys(local.db_names)
  kafka_services = keys(local.db_names)

  # Databases created by the one-off db-init task (init.sql's list, plus Keycloak's own).
  databases = concat(
    ["account_db", "fraud_db", "payment_db", "notification_db", "transaction_history_db"],
    var.deploy_keycloak ? ["keycloak"] : []
  )

  # Who may call whom. Everything else is blocked by security groups.
  callers = {
    "account-service"             = ["api-gateway-service", "payment-service"]
    "fraud-service"               = ["api-gateway-service", "payment-service"]
    "payment-service"             = ["api-gateway-service"]
    "notification-service"        = ["api-gateway-service"]
    "transaction-history-service" = ["api-gateway-service"]
  }

  caller_rules = merge([
    for target, sources in local.callers : {
      for source in sources : "${source}->${target}" => {
        source = source
        target = target
      }
    }
  ]...)

  https = var.certificate_arn != ""
}
