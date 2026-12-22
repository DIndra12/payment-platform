# AWS infrastructure (Terraform)

Deploys the platform to AWS on **ECS Fargate**.

```
Internet -> ALB (public subnets) -> /api/v1/*   -> api-gateway-service -> account / fraud / payment /
                                 |                                         notification / transaction-history
                                 -> /realms/*   -> Keycloak (login, tokens)
                                     (Fargate tasks, private subnets, Cloud Map DNS)
                                        |                              |
                                 Aurora PostgreSQL              MSK (Kafka)
                              (Serverless v2, 1 DB / service    (private subnets)
                               + keycloak DB)
```

| File | Creates |
|---|---|
| `network.tf` | VPC, public + private subnets over 2-3 AZs, internet gateway, NAT gateway(s), S3 gateway endpoint |
| `security_groups.tf` | ALB, per-service, Aurora, MSK and db-init security groups (only the gateway is reachable from the ALB) |
| `ecr.tf` | One ECR repository per service, scan on push, keep last 20 images |
| `aurora.tf` | Aurora PostgreSQL 16 Serverless v2, encrypted, generated master password in Secrets Manager (no automatic rotation, see the file header) |
| `msk.tf` | MSK cluster (2 brokers by default), topic auto-creation on |
| `secrets.tf` | Gateway JWT secret in Secrets Manager |
| `keycloak.tf` | Keycloak 24 on Fargate (production mode, `keycloak` DB on Aurora), ALB rules, admin and test-user secrets, one-off `keycloak-init` task |
| `iam.tf` | ECS execution role (ECR, logs, the app secrets) and an empty task role |
| `ecs.tf` | ECS cluster, Cloud Map namespace, task definitions, services, one-off `db-init` task |
| `alb.tf` | Public ALB, target group for the gateway, HTTP or HTTPS+redirect listeners |

The containers receive the same environment variables as in `docker-compose.yml`
(`DB_HOST`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `KAFKA_BOOTSTRAP_SERVERS`, `*_SERVICE_URL`).
`DB_USER`/`DB_PASSWORD` and `JWT_SECRET` come from Secrets Manager.

### Keycloak

- Clients log in through the ALB: `POST <public_base_url>/realms/payment-platform/protocol/openid-connect/token`
  (`client_id=payment-api`, password grant, same as locally). Tokens carry that public URL as `iss`;
  the gateway checks it and fetches the signing keys from `keycloak.payments.local:8080` inside the VPC.
- Only `/realms/*` and `/resources/*` are routed to Keycloak. `/realms/master` (admin login) returns 403
  and `/admin` is not routed, so the admin console is **not reachable from the internet**.
- `keycloak-init` runs `infrastructure/keycloak/init-keycloak.sh`, the same script as docker-compose.
  It creates `test-user`, `admin-user` and `support-user` with a **generated** password
  (output `keycloak_test_user_password_secret_arn`). Delete or replace them before real users arrive.
- One task, local cache (no clustering on Fargate). A restart logs users out; issued tokens stay valid until they expire.
- Without `certificate_arn` the ALB is HTTP only, so `keycloak-init` sets the realm to `sslRequired=none`
  and passwords travel unencrypted. Use HTTPS for anything beyond a throwaway dev environment.
- To use Cognito or an external Keycloak instead: `deploy_keycloak = false` plus `oidc_issuer_uri` /
  `oidc_jwk_set_uri`. Cognito has no password grant on its token endpoint, so the Postman login flow changes.

## Prerequisites

- Terraform >= 1.6, AWS CLI v2, Docker
- AWS credentials with permission to create the resources above

## Deploy

Run from this directory. The service images do not exist in ECR on the first apply, so
deployment is split in steps.

```bash
cp terraform.tfvars.example terraform.tfvars   # defaults work for dev
terraform init
terraform plan
terraform apply                                # step 1: infra only, services run 0 tasks
```

**Step 2: create the databases** (once; safe to repeat; includes `keycloak`). Use the `db_init_command` output:

```bash
terraform output -raw db_init_command | bash
# watch the log group /ecs/<project>-<env>/db-init for "created: ..." lines
```

**Step 3: build and push the images** (from the repository root):

```bash
eval "$(terraform -chdir=infrastructure/terraform output -raw ecr_login_command)"
REPOS=$(terraform -chdir=infrastructure/terraform output -json ecr_repository_urls)
for s in api-gateway-service account-service fraud-service payment-service notification-service transaction-history-service; do
  url=$(echo "$REPOS" | jq -r ".\"$s\"")
  docker build -f $s/Dockerfile -t $url:latest .
  docker push $url:latest
done
```

On Apple Silicon build with `--platform linux/amd64`, or set `cpu_architecture = "ARM64"`.

**Step 4: start the services and Keycloak**: set `deploy_services = true` in `terraform.tfvars`, then
`terraform apply`. Keycloak needs a few minutes on first start (it builds itself in production mode).

**Step 5: initialise the realm** (once Keycloak is healthy; safe to repeat):

```bash
terraform output -raw keycloak_init_command | bash
# log group /ecs/<project>-<env>/keycloak-init should end with "Keycloak initialization completed!"
```

**Test:**

```bash
PW=$(aws secretsmanager get-secret-value --secret-id "$(terraform output -raw keycloak_test_user_password_secret_arn)" --query SecretString --output text)
TOKEN=$(curl -s -X POST "$(terraform output -raw keycloak_token_url)" \
  -d grant_type=password -d client_id=payment-api -d username=test-user -d "password=$PW" | jq -r .access_token)
curl -H "Authorization: Bearer $TOKEN" "$(terraform output -raw public_base_url)/api/v1/accounts/11111111-1111-1111-1111-111111111111/balance"
```

## Cost (rough, dev defaults, ap-south-1)

NAT gateway, 6 Fargate tasks plus Keycloak (1 vCPU / 2 GB), 2 MSK `kafka.t3.small` brokers and the ALB are the main
fixed costs. Aurora Serverless v2 bills at least the minimum ACU. Run `terraform destroy`
when you are not using it (with `protect_data = false`).

## Known limits and recommended next steps

1. **Outbox publishers are safe with several replicas.** They claim rows with
   `SELECT ... FOR UPDATE SKIP LOCKED`, so two tasks never publish the same row. Events from
   different tasks can still reach Kafka in a different order than they were written;
   consumers dedupe on `eventId` and do not rely on cross-task ordering.
2. **Kafka traffic is plaintext inside the VPC** (port 9092, restricted by security groups).
   Move to TLS-only (`client_broker = "TLS"`, port 9094) once every service passes
   `security.protocol=SSL` to its Kafka clients, including the hand-built consumer factories in
   notification-service and transaction-history-service.
3. **All services use the Aurora master user.** Create one database user per service.
4. **Backend services have no authentication of their own.** Security groups allow only the
   gateway (and payment-service for account/fraud) to reach them, and the gateway refuses
   `/accounts/*/debit`, `/accounts/*/credit` and `/risk/**` with 403. A compromised task inside
   the VPC could still call them; per-service JWT validation would close that gap.
5. **Not included:** WAF on the ALB, autoscaling, Route 53 records,
   CI/CD (ECR push and deploy), CloudWatch alarms, Prometheus/Grafana replacements.
6. **Version defaults are unverified against your account.** `msk_kafka_version = "3.9.x"` is a
   default (3.6.0 was rejected by MSK for standard brokers); `aurora_engine_version` has none and must be set in `terraform.tfvars`. List what your
   region offers with `aws kafka list-kafka-versions` and
   `aws rds describe-db-engine-versions --engine aurora-postgresql`.
7. **State is local.** Enable the S3 backend block in `versions.tf` before sharing the project.
