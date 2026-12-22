# payment-service

Technical documentation generated from the source in `payment-service/`: `pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, `db/migration/V1..V4`, `scripts/*.sql`, all classes under `src/main/java`, and all tests plus `application-test.yml` under `src/test`. The parent `pom.xml` was also read for inherited dependencies.

Base package: `com.payments.platform.paymentservice`. Stack: Spring Boot 3.3.0 and Spring Cloud 2023.0.2 (from the parent), Java 21, servlet (Spring MVC) stack, port `8083`.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
payment-service is the **saga orchestrator** for payment initiation. For each `POST /api/v1/payments` it:

1. Applies idempotency using the `Idempotency-Key` header.
2. Persists a `payments` row with status `INITIATED`.
3. Calls fraud-service (`FraudClient.evaluateRisk`).
4. If approved, calls account-service to debit the payer and credit the payee (`AccountClient.debitAccount` / `creditAccount`).
5. Sets a terminal status, and in the same database transaction writes an `outbox_event` row.
6. A scheduled poller (`OutboxPublisher`) later publishes outbox rows to Kafka.

### Bounded context
It owns the payment lifecycle and the payment domain events (`payment.completed`, `payment.failed`). It does not hold balances or ledger entries (account-service) or risk rules (fraud-service). It has its own database, `payment_db`, with two tables (`payments`, `outbox_event`).

### Key dependencies

Declared in `payment-service/pom.xml`:

| Dependency | Purpose |
|---|---|
| `spring-boot-starter-data-jpa`, `org.postgresql:postgresql` (runtime) | JPA / Hibernate, PostgreSQL driver |
| `flyway-core`, `flyway-database-postgresql` | Schema migrations (Flyway 10 needs the separate PostgreSQL module) |
| `spring-cloud-starter-openfeign` | Declarative HTTP clients (`AccountClient`, `FraudClient`) |
| `io.github.resilience4j:resilience4j-spring-boot3` | `@CircuitBreaker`, `@Retry`, `@TimeLimiter` |
| `spring-kafka` | `KafkaTemplate` used by `OutboxSenderKafkaAdapter` |
| `micrometer-tracing-bridge-otel` | Trace id in MDC / log lines (`traceId`, `spanId`) |
| Test: `spring-boot-testcontainers`, `testcontainers` (`junit-jupiter`, `postgresql`, `kafka`), `spring-cloud-starter-contract-stub-runner` (WireMock), `spring-kafka-test` | Test infrastructure |

Inherited from the parent `pom.xml` (all modules): `spring-boot-starter-web`, `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder`, `micrometer-registry-prometheus`, `lombok` (optional), `spring-boot-starter-test` (test).

Not present: Spring Security, Redis / Spring Cache, Kafka listeners.

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls

| Caller | Call |
|---|---|
| api-gateway-service | Routes `/api/v1/payments/**` to `PAYMENT_SERVICE_URL` (default `http://localhost:8083`) |
| External clients / curl directly | `POST /api/v1/payments`, `GET /api/v1/payments/{paymentId}` (no auth enforced here) |
| Monitoring / Kubernetes | `/actuator/health`, `/actuator/health/liveness|readiness`, `/actuator/prometheus` etc. |

No other backend service calls payment-service.

### Outbound calls (synchronous, OpenFeign)

| Client | Method | Target |
|---|---|---|
| `client.FraudClient` (`@FeignClient(name="fraud-service", url="${external-services.fraud-service-url}")`) | `evaluateRisk` | `POST {fraud}/api/v1/risk/evaluate`, default base URL `http://localhost:8082` |
| `client.AccountClient` (`@FeignClient(name="account-service", url="${external-services.account-service-url}")`) | `debitAccount` | `POST {account}/api/v1/accounts/{accountId}/debit`, default base URL `http://localhost:8081` |
| `client.AccountClient` | `creditAccount` | `POST {account}/api/v1/accounts/{accountId}/credit` |

Payload DTOs (package `client.dto`):

| DTO | Fields (validation) |
|---|---|
| `FraudCheckRequest` (`@Data @Builder`) | `String payerAccountId` (`@NotBlank`), `BigDecimal amount` (`@NotNull`, `@Positive`), `String currency` (`@NotBlank`, `@Pattern ^[A-Z]{3}$`) |
| `FraudCheckResponse` (record) | `int riskScore`, `RiskDecision decision`, `List<String> reasons` (all `@JsonProperty`) |
| `RiskDecision` (enum) | `APPROVE`, `REJECT` |
| `DebitRequest` (`@Data @Builder`, used for both debit and credit) | `BigDecimal amount` (`@NotNull`, `@Positive`), `String referenceId` (`@NotNull`). `referenceId` is set to the payment id. |

Bean validation annotations on these DTOs are only exercised in `ClientDtoValidationTest`. The Feign calls have no `@Valid`, so they are not enforced at runtime.

**Timeouts, retry, circuit breaker, fallbacks** (configured in `application.yml` under `resilience4j.*`, instances `account-service` and `fraud-service`):

| Concern | account-service | fraud-service |
|---|---|---|
| Circuit breaker | `failure-rate-threshold: 50`, `sliding-window-size: 10`, `minimum-number-of-calls: 5`, `wait-duration-in-open-state: 30000`, `permitted-number-of-calls-in-half-open-state: 2`, `slow-call-rate-threshold: 100`, `slow-call-duration-threshold: 3000` | same values |
| Retry | `max-attempts: 3`, `wait-duration: 100`, `interval-function: exponential`, `exponential-backoff-multiplier: 2` | same values |
| Time limiter | `timeout-duration: 2s`, `cancel-running-future: true` | none (a comment in `FraudClient` says the HTTP client timeout applies) |
| Feign HTTP timeouts | not configured (Feign defaults) | not configured (Feign defaults) |
| Fallback | `AccountClient.debitAccountFallback` / `creditAccountFallback` return `CompletableFuture.failedFuture(new RuntimeException("Account service unavailable, debit|credit queued for retry", ex))`. Nothing is actually queued. | `FraudClient.evaluateRiskFallback` returns `FraudCheckResponse(0, APPROVE, ["Fraud service unavailable, defaulting to APPROVE"])`, so the service **fails open**. |

Caveats I could not verify without running the service (see section 6, observations): whether the Resilience4j annotations placed on `@FeignClient` interface methods are applied, and how the `CompletableFuture<Void>` return type of `AccountClient` is decoded.

### Kafka event flows

**Consumed topics:** none. `spring.kafka.consumer.*` is configured (`group-id: payment-service-group`) but no `@KafkaListener` exists in this module.

**Produced topics:** published by `outbox.OutboxPublisher` through `OutboxSenderKafkaAdapter` (`KafkaTemplate<String,String>`). The Kafka topic equals `outbox_event.event_type`.

| Topic | Partition key | Trigger | Payload |
|---|---|---|---|
| `payment.completed` | `outbox_event.aggregate_id` (the payment id as a string) | `PaymentOrchestratorService.updatePaymentState` with `PaymentStatus.COMPLETED` | JSON below |
| `payment.failed` | same | status `FAILED` or `REJECTED_BY_FRAUD` | JSON below plus `failureReason` |

Payload (built as a `LinkedHashMap` in `createOutboxEvent`, serialized to `JsonNode`, sent as a JSON string; the value serializer is `StringSerializer`):

| Field | Type | Notes |
|---|---|---|
| `eventId` | String (random UUID) | Consumer dedupe key |
| `paymentId` | UUID | |
| `payerAccountId` | UUID | |
| `payeeAccountId` | UUID | |
| `amount` | number (BigDecimal) | |
| `currency` | String | |
| `status` | String | `PaymentStatus` name |
| `occurredAt` | String | `ISO_LOCAL_DATE_TIME`, no zone suffix |
| `traceId` | String or null | from `MDC.get("traceId")` |
| `failureReason` | String | only on `payment.failed` |

Other topic names appear only in tests (`payment.initiated` in `OutboxPublisherTest`). `account.debited` and `account.credited` are produced by account-service.

---

## 3. Offered APIs (REST / Gateway Endpoints)

One `@RestController`: `api.PaymentController`, `@RequestMapping("/api/v1/payments")`. There is no `@RestControllerAdvice` or `@ExceptionHandler` in the module, so errors use Spring's default handling, and `server.error.include-message=always` adds the message to the default error body.

### 3.1 `POST /api/v1/payments` (initiate payment)

| Item | Detail |
|---|---|
| Method / path | `POST /api/v1/payments` |
| Header | `Idempotency-Key` (required, `@RequestHeader`, String). The DB column is `VARCHAR(64)`; no length validation in code. |
| Body | `PaymentRequest` (`@Valid`, JSON) |
| Success | `202 Accepted` with `PaymentResponse` |
| Errors | `400` if the `Idempotency-Key` header is missing, the body fails validation, or the JSON is malformed (Spring defaults). Failures inside the saga are not errors. They return `202` with `status` `FAILED` or `REJECTED_BY_FRAUD` and the reason in `message`. |
| Auth | None in this service |

`PaymentRequest` (`@Data`):

| Field | Type | Validation |
|---|---|---|
| `payerAccountId` | `UUID` | `@NotNull` ("Payer account ID cannot be null") |
| `payeeAccountId` | `UUID` | `@NotNull` ("Payee account ID cannot be null") |
| `amount` | `BigDecimal` | `@NotNull`, `@DecimalMin("0.01")` |
| `currency` | `String` | `@NotBlank`, `@Pattern("^[A-Z]{3}$")` |

`PaymentResponse` (`@Data @Builder`):

| Field | Type | Notes |
|---|---|---|
| `paymentId` | `UUID` | |
| `status` | `PaymentStatus` | |
| `message` | `String` | Mapped from `Payment.failureReason`. For a completed payment this is `"Payment successful"`. |

Example (matches the call made earlier): `202 {"paymentId":"aa4828f0-…","status":"COMPLETED","message":"Payment successful"}`. Note that the README's "status: INITIATED" example is out of date; the saga runs synchronously and the response carries the final status.

Idempotent retry: a repeated `Idempotency-Key` returns the stored payment (with its current status) and does not re-run the saga. The request body is not compared with the original.

### 3.2 `GET /api/v1/payments/{paymentId}`

| Item | Detail |
|---|---|
| Path param | `paymentId` (`UUID`; a non-UUID value gives 400 from Spring) |
| Success | `200` with `PaymentResponse` |
| Not found | `404` with empty body |
| Auth | None in this service |

### 3.3 Actuator (`management.endpoints.web.exposure.include = health,info,metrics,prometheus,loggers`)
`/actuator/health` (details always shown; liveness and readiness probes enabled), `/actuator/info`, `/actuator/metrics`, `/actuator/prometheus`, `/actuator/loggers`. Unauthenticated. `/actuator/loggers` allows changing log levels at runtime, which is worth restricting outside local use.

### 3.4 Security
No Spring Security dependency. Authentication is expected at the API gateway. Anything that can reach port 8083 directly can initiate payments for any account.

---

## 4. Database Schema & Table Responsibilities

Database: `payment_db` (PostgreSQL). Migrations: Flyway, `src/main/resources/db/migration`. `spring.jpa.hibernate.ddl-auto=validate`.

### 4.1 Migration history

| Version | File | Effect |
|---|---|---|
| V1 | `V1__init_payment_schema.sql` | Creates `payments` |
| V2 | `V2__create_outbox.sql` | Creates `outbox_event` (payload already `JSONB`) |
| V3 | `V3__migrate_payload_to_jsonb.sql` | `ALTER COLUMN payload TYPE jsonb USING (...)`. Because V2 already creates `JSONB`, this is effectively a no-op on a fresh database. |
| V4 | `V4__payment_idempotency_and_money.sql` | Adds `payments.idempotency_key` (backfilled with `id::text`, then `NOT NULL`), unique index `uk_payments_idempotency_key`, `amount` to `NUMERIC(19,4)`, `status` to `VARCHAR(30)`, `failure_reason` to `TEXT` |

Helper scripts (not run by Flyway): `scripts/preview_payload_migration.sql` (PL/pgSQL scan for rows whose payload cannot be cast to jsonb) and `scripts/rollback_payload_to_text.sql` (converts `payload` back to `text`).

### 4.2 Table `payments` (entity `persistence.entity.Payment`)
Purpose: one row per payment attempt, the authoritative saga state.

| Column | Type | Constraints / notes |
|---|---|---|
| `id` | `UUID` | PK. `@GeneratedValue(strategy = GenerationType.UUID)`. |
| `idempotency_key` | `VARCHAR(64)` | `NOT NULL`, unique index `uk_payments_idempotency_key`. Entity: `@Column(nullable=false, unique=true, length=64)`. |
| `payer_account_id` | `UUID` | `NOT NULL`. Logical reference to account-service; no foreign key (separate database). |
| `payee_account_id` | `UUID` | `NOT NULL`. Same. |
| `amount` | `NUMERIC(19,4)` | `NOT NULL` |
| `currency` | `VARCHAR(3)` | `NOT NULL` |
| `status` | `VARCHAR(30)` | `NOT NULL`. `@Enumerated(EnumType.STRING)` of `PaymentStatus`. |
| `failure_reason` | `TEXT` | Nullable. Also holds the success message `"Payment successful"`. |
| `created_at` | `TIMESTAMP` | `NOT NULL`. `@CreationTimestamp`. |
| `updated_at` | `TIMESTAMP` | `NOT NULL`. `@UpdateTimestamp`. |

Indexes: primary key on `id` and the unique index on `idempotency_key`. No index on `payer_account_id`, `payee_account_id` or `status`.

### 4.3 Table `outbox_event` (entity `outbox.OutboxEvent`)
Purpose: transactional outbox. Rows are written in the same transaction as the payment state change and published later by `OutboxPublisher`.

| Column | Type | Notes |
|---|---|---|
| `id` | `BIGSERIAL` | PK. `GenerationType.IDENTITY`. |
| `aggregate_id` | `VARCHAR(255)` | `NOT NULL`. Payment id as string. Used as the Kafka message key. |
| `aggregate_type` | `VARCHAR(255)` | `NOT NULL`. `"payment"`. |
| `event_type` | `VARCHAR(255)` | `NOT NULL`. Doubles as the Kafka topic (`payment.completed`, `payment.failed`). |
| `payload` | `JSONB` | `NOT NULL`. `JsonNode`, mapped with `@JdbcTypeCode(SqlTypes.JSON)`, `@Convert(JsonNodeConverter)` and `columnDefinition="jsonb"`. |
| `created_at` | `TIMESTAMP` | Default `CURRENT_TIMESTAMP`. The entity also initializes `LocalDateTime.now()`. |
| `published` | `BOOLEAN` | Default `FALSE`. Set to `true` after the send call. |

Indexes: only the primary key. `findByPublishedFalse()` therefore scans the table, which will matter once published rows accumulate. There is no cleanup of published rows.

### 4.4 Relationships, transactions, locking
- **JPA relationships**: none (`@OneToMany` / `@ManyToOne` are not used). The two tables are not linked by a foreign key; `outbox_event.aggregate_id` refers to `payments.id` only by convention.
- **Transactions**: `PaymentOrchestratorService.processPayment` is annotated with `jakarta.transaction.@Transactional` (not Spring's). The whole saga runs inside one database transaction, including the Feign HTTP calls. The payment insert, status update and outbox insert commit together at the end. The `payments` row with `INITIATED` is therefore not visible to other sessions while the calls are in flight. Spring Data repositories use their own default transactions otherwise. `OutboxPublisher.publishEvents` has no `@Transactional`; each `repository.save` commits separately.
- **Locking**: none. There is no `@Version` field and no pessimistic locking. Concurrent requests with the same idempotency key rely on the unique index: the second insert fails with a constraint violation (surfaces as a 500, see observations).
- **Batching**: `spring.jpa.properties.hibernate.jdbc.batch_size=50`.

---

## 5. Configuration Details (`application.yml` & Environment)

Single file `src/main/resources/application.yml`; test overrides in `src/test/resources/application-test.yml` (profile `test`). No `spring.profiles.active` default is set.

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `spring.application.name` | `payment-service` |
| `server.port` | `8083` |
| `server.error.include-message` | `always` |
| Virtual threads (`spring.threads.virtual.enabled`) | not set |
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus,loggers` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled` / `readinessState.enabled` | `true` / `true` |
| `management.metrics.tags.application` | `${spring.application.name}` |
| `management.tracing.sampling.probability` | `1.0` |
| `logging.level.root` / `logging.level.com.payments.platform` | `INFO` / `DEBUG` |

`logback-spring.xml`: console appender with `LogstashEncoder` (JSON), MDC keys `traceId`, `spanId`, `correlationId`, `idempotencyKey`, custom field `service`. Nothing in this module sets `correlationId` or `idempotencyKey` in the MDC.

Application class `PaymentServiceApplication`: `@SpringBootApplication`, `@EnableFeignClients`, `@EnableScheduling`, `@EnableConfigurationProperties(ExternalServicesProperties.class)`.

### 5.2 PostgreSQL / JPA / HikariCP / Flyway

| Property | Value |
|---|---|
| `spring.datasource.url` | `${SPRING_DATASOURCE_URL:jdbc:postgresql://${DB_HOST:localhost}:${DB_PORT:5432}/${DB_NAME:payment_db}}` |
| `spring.datasource.username` | `${DB_USER:postgres}` |
| `spring.datasource.password` | `${DB_PASS:postgres}` |
| `spring.datasource.driver-class-name` | `org.postgresql.Driver` |
| `spring.datasource.hikari.maximum-pool-size` | `10` |
| `spring.datasource.hikari.minimum-idle` | `2` |
| `spring.datasource.hikari.connection-timeout` | `20000` (ms) |
| `spring.jpa.database-platform` | `org.hibernate.dialect.PostgreSQLDialect` |
| `spring.jpa.hibernate.ddl-auto` | `validate` |
| `spring.jpa.show-sql` | `false` |
| `spring.jpa.properties.hibernate.format_sql` | `false` |
| `spring.jpa.properties.hibernate.jdbc.batch_size` | `50` |
| `spring.flyway.enabled` | `true` |
| `spring.flyway.baseline-on-migrate` | `true` |

Because the saga holds a DB transaction (and so a pooled connection) during the Feign calls, a slow downstream service can exhaust the 10-connection pool.

### 5.3 Kafka

| Property | Value |
|---|---|
| `spring.kafka.bootstrap-servers` | `${KAFKA_BOOTSTRAP_SERVERS:localhost:9094}` (9094 is the external listener in docker-compose) |
| `spring.kafka.producer.key-serializer` | `org.apache.kafka.common.serialization.StringSerializer` |
| `spring.kafka.producer.value-serializer` | `org.apache.kafka.common.serialization.StringSerializer` (must stay a string serializer because the payload is already JSON; see `OutboxPublisherTest`) |
| `spring.kafka.producer.acks` | `all` |
| `spring.kafka.producer.retries` | `3` |
| `spring.kafka.consumer.group-id` | `payment-service-group` |
| `spring.kafka.consumer.auto-offset-reset` | `earliest` |
| `spring.kafka.consumer.key-deserializer` | `StringDeserializer` |
| `spring.kafka.consumer.value-deserializer` | `org.springframework.kafka.support.serializer.JsonDeserializer` |
| `spring.json.trusted.packages` | not set (unused, no consumers) |
| DLQ / error handlers | none |
| Idempotent producer (`enable.idempotence`) | not set explicitly |
| `outbox.publisher.enabled` | read by `@ConditionalOnProperty` on `OutboxPublisher` (`matchIfMissing = true`); not in `application.yml`; `false` in `application-test.yml` |
| Poll interval | hard-coded `@Scheduled(fixedDelay = 5000)` |

### 5.4 Resilience and external services

See the table in section 2 for all `resilience4j.*` keys. Notes:
- `failure-threshold` appears under each circuit-breaker instance but is not a Resilience4j property (only `failure-rate-threshold` is). It has no effect.
- `resilience4j.timelimiter.instances` exists only for `account-service`.
- `external-services.account-service-url` = `${ACCOUNT_SERVICE_URL:http://localhost:8081}`
- `external-services.fraud-service-url` = `${FRAUD_SERVICE_URL:http://localhost:8082}`

### 5.5 `@ConfigurationProperties`

`config.ExternalServicesProperties` (record, `@ConfigurationProperties(prefix="external-services")`, `@Validated`): `accountServiceUrl` and `fraudServiceUrl`, both `@NotBlank`. This gives fail-fast startup if a URL is empty. The Feign clients read the same keys via `${...}` placeholders instead of this bean.

`config.FeignClientConfig`: defines a `@Bean ObjectMapper feignObjectMapper` with `FAIL_ON_UNKNOWN_PROPERTIES=true`. Because Boot's own `ObjectMapper` auto-configuration backs off when an `ObjectMapper` bean exists, this plain mapper (no Java-time or other modules registered) may also be the one used by Spring MVC and injected into `PaymentOrchestratorService`. Unverified; see observations.

### 5.6 Security / caching
No security configuration. No Redis or Spring Cache.

### 5.7 Test configuration (`application-test.yml`)
`spring.kafka.bootstrap-servers=localhost:9094`, `producer.acks=none`, `producer.retries=0`, `outbox.publisher.enabled=false`, `logging.level.org.springframework.kafka=WARN`.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **Saga (orchestration)** | `orchestration.PaymentOrchestratorService.processPayment`, `orchestration.PaymentStatus` | Central orchestrator sequences fraud check, debit, credit, then final state. Implemented statuses in use: `INITIATED`, `COMPLETED`, `REJECTED_BY_FRAUD`, `FAILED`. The enum also defines `RISK_CHECKED`, `DEBITED`, `CREDITED`, `COMPENSATED`, which nothing sets. No compensating credit is issued if the credit step fails after a successful debit. |
| **Transactional Outbox** | `outbox.OutboxEvent`, `OutboxEventRepository`, `OutboxPublisher`, `OutboxSender`, `OutboxSenderKafkaAdapter`, `JsonNodeConverter`; `PaymentOrchestratorService.createOutboxEvent` | Event row inserted in the same DB transaction as the payment update; a scheduled poller (`@Scheduled(fixedDelay=5000)`) publishes unpublished rows and marks them. |
| **Idempotency key** | `PaymentController` (`Idempotency-Key` header), `PaymentOrchestratorService.processPayment`, `PaymentRepository.findByIdempotencyKey`, unique index `uk_payments_idempotency_key` (V4) | Look up before insert; the DB unique index is the backstop. The key is passed to account-service indirectly through `referenceId` = payment id. |
| **Circuit Breaker / Retry / Time Limiter** | `client.AccountClient`, `client.FraudClient`, `resilience4j.*` in `application.yml` | Resilience4j annotations with fallback methods (see section 2). |
| **Fallback / fail-open** | `FraudClient.evaluateRiskFallback` | Defaults to `APPROVE` when fraud-service is unavailable. |
| **Adapter / Port** | `outbox.OutboxSender` (port), `OutboxSenderKafkaAdapter` (adapter), `TestOutboxSenderConfig` (test stub) | Isolates Kafka from the publisher; allows replacement in tests. |
| **Conditional bean / feature toggle** | `OutboxPublisher` with `@ConditionalOnProperty(name="outbox.publisher.enabled", matchIfMissing=true)` | Disabled in the `test` profile. |
| **Builder** | `Payment` (`@Builder`), `PaymentResponse`, `DebitRequest`, `FraudCheckRequest` | Lombok builders. |
| **DTO / Mapper** | `api.PaymentRequest`, `api.PaymentResponse`, `client.dto.*`, `PaymentOrchestratorService.mapToResponse` | Manual entity-to-DTO mapping. No MapStruct. |
| **Repository** | `persistence.PaymentRepository`, `outbox.OutboxEventRepository` | Spring Data JPA. |
| **Attribute converter** | `outbox.JsonNodeConverter` (`AttributeConverter<JsonNode,String>`) | JSON column mapping. |
| **Fail-fast configuration** | `config.ExternalServicesProperties` (`@Validated`), `ddl-auto: validate`, `FeignClientConfig` (unknown properties fail) | |
| **Event-carried state / dedupe key** | `createOutboxEvent` fields `eventId`, `status`, `occurredAt` | Consumers can dedupe on `eventId`. |
| **Message key for ordering** | `OutboxPublisher` passes `aggregateId` as key | All events of one payment go to one partition. |

Patterns **not** present: Strategy, Factory, Specification, Event Sourcing, CQRS (the CQRS read model is in transaction-history-service), optimistic or pessimistic locking.

### Observations from reading the code
These are my findings from reading the source. I did not run the service or tests to confirm them, and I changed no code.

1. **`AccountClient` futures are never awaited.** `debitAccount` and `creditAccount` return `CompletableFuture<Void>`, and `processPayment` ignores the return values. If those calls fail asynchronously, the exception never reaches the `catch` block and the payment can be marked `COMPLETED` regardless. It is also not clear that Spring Cloud OpenFeign decodes a `CompletableFuture` return type at all by default. The earlier curl test returned `COMPLETED`, which does not tell us whether debit/credit actually ran. Check the account-service ledger for payment `aa4828f0-e502-48dd-8407-6284f72bd85c`.
2. **No compensation.** If the credit fails after the debit succeeded, the status becomes `FAILED` and the payer stays debited. `COMPENSATED` exists in the enum but is never used.
3. **Resilience4j on Feign interfaces.** The annotations are on interface methods of `@FeignClient` proxies. Whether the Resilience4j aspects apply there depends on how Spring AOP proxies these beans. The fallback methods are `default` methods on the interface. Test this directly, for example by stopping fraud-service and checking that the fallback `APPROVE` is returned.
4. **Fail-open fraud fallback** approves all payments when fraud-service is down or the circuit is open. That is a deliberate comment in the code ("advisory, not blocking") but it is a business decision to review.
5. **Long transaction around HTTP calls.** The `@Transactional` boundary includes the Feign calls (up to 3 retries with backoff plus timeouts), holding a Hikari connection from a pool of 10.
6. **Idempotency races.** Two concurrent requests with the same key can both pass `findByIdempotencyKey`; the loser hits the unique index and returns a generic 500. A reused key with a different body returns the first payment's result with no conflict error.
7. **Outbox publishing can lose or duplicate events.** `kafkaTemplate.send` is asynchronous and its result is not checked, but `published=true` is saved immediately. A failed send is never retried. With more than one instance, both pollers can read the same unpublished rows and publish duplicates (no `FOR UPDATE SKIP LOCKED`). One bad row can also stop the loop for the rest of the batch (exceptions are not caught per event). Consumers should dedupe on `eventId`.
8. **Outbox creation errors are swallowed** (`createOutboxEvent` logs and continues), so a failed outbox insert means a payment without an event. The code comment states this is intentional.
9. **`OutboxEvent.payload` mapping** uses both `@JdbcTypeCode(SqlTypes.JSON)` and `@Convert(JsonNodeConverter)`. The integration tests pass with this mapping, but the two mechanisms overlap.
10. **Custom `ObjectMapper` bean** (`FeignClientConfig.feignObjectMapper`) replaces Boot's auto-configured one, so the controller may now reject request bodies with unknown fields and lack Java-time module support. The outbox payload happens to use only strings, UUIDs and `BigDecimal`, so it works.
11. **Unused config.** Kafka consumer properties (no listeners), `resilience4j.circuitbreaker.instances.*.failure-threshold`, and MDC keys `correlationId` / `idempotencyKey` (never set).
12. **Hibernate column naming** relies on Spring's default naming strategy (`payerAccountId` maps to `payer_account_id`).
13. **No authentication, no `/actuator` protection** in this service. `/actuator/loggers` is exposed.
14. **Test selection.** The parent Surefire config runs only `**/unit/**/*Test.java` and `**/*ApplicationTests.java` by default; `OutboxIntegrationTest`, `OutboxPublisherTest` and the acceptance test run only under the integration / acceptance profiles in the parent POM, which I did not read in full.

---

## Tests (`src/test/java/com/payments/platform/paymentservice`)

| Class | Type | Covers |
|---|---|---|
| `unit.api.PaymentControllerGetPaymentTest` | unit (Mockito) | `GET` returns 200 with the payment, or 404 when the optional is empty |
| `unit.api.PaymentRequestValidationTest` | unit (Bean Validation) | `PaymentRequest` constraints |
| `unit.client.dto.ClientDtoValidationTest` | unit (Bean Validation) | `DebitRequest`, `FraudCheckRequest` constraints |
| `integration.PaymentServiceApplicationTests` | `@SpringBootTest` + Testcontainers `postgres:16-alpine` | Context loads (profile `test`) |
| `integration.outbox.OutboxIntegrationTest` | `@SpringBootTest` + Postgres | `outbox_event.payload` column is `jsonb` |
| `integration.outbox.OutboxPublisherTest` | `@SpringBootTest` + Postgres + Kafka (`confluentinc/cp-kafka:7.6.1`) | Publishes raw payload JSON with the aggregate id as key, and marks the row `published` (topic `payment.initiated`) |
| `acceptance.PaymentOrchestrationAcceptanceTest` | `@SpringBootTest` (random port) + Postgres + WireMock | Happy path through fraud and account stubs; asserts `202`, status `COMPLETED` in the DB, and a single `payment.completed` outbox row. It does not cover rejection, failure, idempotent retry or compensation. |
| `TestOutboxSenderConfig` | test helper | No-op `OutboxSender` bean |
