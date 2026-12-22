# transaction-history-service

Technical documentation generated from the source in `transaction-history-service/`: `pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, `db/migration/V1__init_transaction_history_schema.sql`, every class under `src/main/java`, and the tests plus `application-test.yml` under `src/test` (test class names and `@DisplayName` text; I did not read the test bodies in full). The parent `pom.xml` was read for inherited dependencies.

Base package: `com.payments.platform.transactionhistoryservice`. Stack: Spring Boot 3.3.0, Java 21, servlet (Spring MVC) stack, port `8085`.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
transaction-history-service is the **CQRS read side** of the platform. It consumes four Kafka topics and merges them into one denormalized row per payment in `transaction_history`, then serves account-scoped history queries over REST.

It exists so that "show me this account's transactions" does not have to query the transactional databases of payment-service or account-service.

### Bounded context
Read-only, eventually consistent transaction views. It never writes to other services and never calls them. If it is down, payments still complete; its history becomes stale until it catches up from its committed offsets. It owns the database `transaction_history_db` with two tables: `transaction_history` and `processed_event`.

### What makes it hard
The projector (`projection.TransactionProjector`) is built for three input problems (documented in its Javadoc): duplicate delivery (at-least-once), no ordering across the four topics (the debit and credit legs of a payment use different partitions), and partial payloads. The result is that the final row is the same regardless of the order the events arrive in.

### Key dependencies

Declared in `transaction-history-service/pom.xml`:

| Dependency | Purpose |
|---|---|
| `spring-boot-starter-data-jpa`, `org.postgresql:postgresql` (runtime) | JPA, PostgreSQL driver |
| `flyway-core`, `flyway-database-postgresql` | Schema migration |
| `spring-kafka` | Consumers and the dead-letter producer |
| `micrometer-tracing-bridge-otel` | Trace id in logs |
| Test: `spring-boot-testcontainers`, `testcontainers` (`junit-jupiter`, `postgresql`, `kafka`), `spring-kafka-test`, `awaitility` | Testing |

Inherited from the parent: `spring-boot-starter-web`, `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder`, `micrometer-registry-prometheus`, `lombok`, `spring-boot-starter-test`.

Not present: OpenFeign, Resilience4j, Spring Security, Redis.

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls

| Caller | Call |
|---|---|
| api-gateway-service | Routes `/api/v1/transactions/**` to `TRANSACTION_HISTORY_SERVICE_URL` (default `http://localhost:8085`), JWT required at the gateway |
| External clients / curl directly | The three query endpoints in section 3 (no auth enforced here) |
| Monitoring / Kubernetes | Actuator endpoints |

### Outbound calls
None. No `RestTemplate`, `WebClient` or `OpenFeign`, so no URLs, timeouts or fallbacks (the application class Javadoc states this on purpose).

### Kafka event flows

#### Consumed topics
All four listeners use consumer group `${spring.kafka.consumer.group-id}` (default `transaction-history-service`, env `KAFKA_GROUP_ID`).

| Topic | Producer | Listener | Container factory | DTO | Projector method |
|---|---|---|---|---|---|
| `payment.completed` | payment-service outbox | `kafka.PaymentEventConsumer.onPaymentCompleted` | `paymentCompletedListenerContainerFactory` | `dto.PaymentCompletedEvent` | `TransactionProjector.onPaymentCompleted` |
| `payment.failed` | payment-service outbox | `kafka.PaymentEventConsumer.onPaymentFailed` | `paymentFailedListenerContainerFactory` | `dto.PaymentFailedEvent` | `onPaymentFailed` |
| `account.debited` | account-service outbox | `kafka.AccountEventConsumer.onAccountDebited` | `accountDebitedListenerContainerFactory` | `dto.AccountDebitedEvent` | `onAccountDebited` |
| `account.credited` | account-service outbox | `kafka.AccountEventConsumer.onAccountCredited` | `accountCreditedListenerContainerFactory` | `dto.AccountCreditedEvent` | `onAccountCredited` |

DTO schemas (all `@JsonIgnoreProperties(ignoreUnknown = true)`, Lombok `@Getter @Setter @NoArgsConstructor @AllArgsConstructor @Builder @ToString`):

| DTO | Fields |
|---|---|
| `PaymentCompletedEvent` | `UUID paymentId`, `UUID payerAccountId`, `UUID payeeAccountId`, `BigDecimal amount`, `String currency`; optional: `UUID eventId`, `String status`, `LocalDateTime occurredAt`, `String traceId` |
| `PaymentFailedEvent` | same as above plus `String failureReason` |
| `AccountDebitedEvent` | `UUID referenceId` (= payment id), `UUID accountId`, `UUID ledgerEntryId`, `BigDecimal amount`, `String currency`; optional: `UUID eventId`, `LocalDateTime occurredAt`, `String traceId` |
| `AccountCreditedEvent` | same as `AccountDebitedEvent` |

Notes on the wire format: account-service's events also carry `entryType`, which these DTOs ignore, and they carry no `currency`, so `currency` is null on account events (it is filled by the payment events). The Javadoc on the payment DTOs says only five fields are guaranteed and that `eventId` / `occurredAt` are absent; payment-service now sends them (see its `createOutboxEvent`), so that wording is out of date.

Business action per event (`TransactionProjector.project`, shared by all four):
1. Reject events with no correlation key (`paymentId` / `referenceId`) with `InvalidEventException`.
2. Dedupe: skip if `processed_event` already has `(payment_id, event_type)` (result `SKIPPED_DUPLICATE`).
3. Load the `transaction_history` row for the payment, or create a partial one.
4. Merge the event's fields. A known value is never overwritten (`coalesce(existing, incoming)`). A missing `occurredAt` falls back to `LocalDateTime.now()`.
5. Record the event type in `events_seen` and recompute `status`.
6. Save the row and a `processed_event` row in the same transaction.

What each event contributes:

| Event | Fields merged |
|---|---|
| `payment.completed` | payer, payee, amount, currency, `trace_id`, `completed_at` |
| `payment.failed` | payer, payee, amount, currency, `trace_id`, `failure_reason`, `completed_at` |
| `account.debited` | `payer_account_id` = event `accountId`, amount, currency, `trace_id`, `debit_ledger_id`, `debited_at` |
| `account.credited` | `payee_account_id` = event `accountId`, amount, currency, `trace_id`, `credit_ledger_id`, `credited_at` |

Status derivation (`TransactionProjector.deriveStatus`, a pure function of events seen): `payment.completed` seen gives `COMPLETED`; otherwise `payment.failed` seen gives `FAILED`; otherwise (only `account.*` events) `IN_PROGRESS`.

Deserialization and acknowledgment (`kafka.KafkaConsumerConfig`): one `ConsumerFactory` per DTO type, with `ErrorHandlingDeserializer` wrapping `JsonDeserializer`, `USE_TYPE_INFO_HEADERS=false` and `VALUE_DEFAULT_TYPE` set to the DTO class, because payment-service publishes bare JSON with no type header. Listeners acknowledge manually, after the projector's transaction has committed. On a `RuntimeException` the listener does not acknowledge and rethrows, so the error handler decides (retry or dead-letter).

#### Produced topics
The service produces only dead-letter records, through `DeadLetterPublishingRecoverer` and `dltKafkaTemplate`.

| Topic | Partition | Key | Trigger | Payload |
|---|---|---|---|---|
| `payment.completed.DLT` | `-1` (broker chooses) | the original record key (as received) | Record failed after retries, or failed with a non-retryable exception | Original bytes for deserialization failures; otherwise the DTO serialized as JSON |
| `payment.failed.DLT` | `-1` | same | same | same |
| `account.debited.DLT` | `-1` | same | same | same |
| `account.credited.DLT` | `-1` | same | same | same |

The DLT topic is `<source topic>.DLT`. Whether the topics are auto-created depends on the broker setting; this module does not create them. Spring's recoverer also adds exception-info headers (I did not verify the header names).

Retry policy (`kafkaErrorHandler`): `DefaultErrorHandler` with `FixedBackOff(1000 ms, 2 retries)`, so up to 3 attempts. Not retried (sent straight to the DLT): `DeserializationException`, `InvalidEventException`, `IllegalArgumentException`. Retried: everything else, such as database errors and the unique-key conflict when two events create the same new row at once.

---

## 3. Offered APIs (REST / Gateway Endpoints)

One `@RestController`: `api.TransactionHistoryController`, `@RequestMapping("/api/v1/transactions")`, annotated `@Validated`. Errors are handled by `exception.GlobalExceptionHandler`. All three endpoints are `GET` and read-only.

### 3.1 `GET /api/v1/transactions/account/{accountId}`: paged account history, newest first

| Param | Where | Type | Rules |
|---|---|---|---|
| `accountId` | path | `UUID` | required |
| `status` | query | `TransactionStatus` (`IN_PROGRESS`, `COMPLETED`, `FAILED`) | optional |
| `direction` | query | `TransactionDirection` (`DEBIT`, `CREDIT`) | optional. `DEBIT` = account is payer, `CREDIT` = account is payee |
| `from` | query | `LocalDateTime` | optional, `@DateTimeFormat(iso = DATE_TIME)`; filters `created_at >= from` |
| `to` | query | `LocalDateTime` | optional, same format; filters `created_at <= to` |
| `page` | query | `int` | default `0`, `@Min(0)` |
| `size` | query | `int` | default `20`, `@Min(1)`, `@Max(100)` |

No request headers needed, no body. Response `200` with `TransactionPageResponse`:

| Field | Type |
|---|---|
| `accountId` | `UUID` |
| `page`, `size` | `int` |
| `totalElements` | `long` |
| `totalPages` | `int` |
| `transactions` | `List<TransactionResponse>` |

### 3.2 `GET /api/v1/transactions/{paymentId}`: one transaction

| Param | Where | Type | Rules |
|---|---|---|---|
| `paymentId` | path | `UUID` | required |
| `accountId` | query | `UUID` | optional. Sets the perspective for `direction` and `counterpartyAccountId`. |

Response `200` with `TransactionResponse`; `404` if the payment has not been projected.

`TransactionResponse` fields: `UUID paymentId`; `TransactionDirection direction` (null if no perspective account or it is not a party); `UUID counterpartyAccountId`; `UUID payerAccountId`; `UUID payeeAccountId`; `BigDecimal amount`; `String currency`; `TransactionStatus status`; `String failureReason`; `LocalDateTime debitedAt`, `creditedAt`, `completedAt`; `UUID debitLedgerId`, `creditLedgerId`; `String traceId`; `String eventsSeen` (comma-separated list of the event types projected so far); `LocalDateTime createdAt`, `updatedAt`.

Null fields are meaningful: for example a null `creditedAt` with a non-null `debitedAt` means the credit event has not been projected yet. If an account is both payer and payee, `DEBIT` wins.

### 3.3 `GET /api/v1/transactions/account/{accountId}/summary`

Path param `accountId` (`UUID`). Response `200` with `TransactionSummaryResponse`:

| Field | Type | Notes |
|---|---|---|
| `accountId` | `UUID` | |
| `totalTransactions` | `long` | Rows where the account is payer or payee |
| `totalOutgoing` | `BigDecimal` | Sum of `COMPLETED` payments where the account is payer |
| `totalIncoming` | `BigDecimal` | Sum of `COMPLETED` payments where the account is payee |
| `countByStatus` | `Map<TransactionStatus, Long>` | Every status present, with 0 when no rows |

Sums add raw amounts across currencies, so they are meaningful only for single-currency accounts.

### 3.4 Error responses (`GlobalExceptionHandler`)

Body shape: `{timestamp, status, error, message}` (the `details` map is added for validation errors).

| Status | Cause |
|---|---|
| `400` | `ConstraintViolationException` (bad `page` / `size`): message "Invalid request parameter" plus `details` |
| `400` | `MethodArgumentTypeMismatchException` (malformed UUID, bad enum, bad date): "Parameter '<name>' has an invalid value: <value>" |
| `400` | `MethodArgumentNotValidException`: "Validation failed" plus `details` (no endpoint currently takes a validated body) |
| `404` | `TransactionNotFoundException`: "No transaction history found for payment <id> (it may not have been projected yet)" |
| `500` | Any other exception: "An unexpected error occurred" (logged with the stack trace) |

### 3.5 Security
**None.** The controller's Javadoc states this is a known gap: any caller can read any account's history. The intended control is JWT validation at the API gateway with the token subject checked against `accountId`. The gateway validates the JWT but does not compare the subject to the requested account (see the gateway doc), so this gap remains open. Treat the service as internal-only.

### 3.6 Actuator
`management.endpoints.web.exposure.include = health,info,metrics,prometheus,loggers`. `/actuator/health` shows details and has liveness and readiness probes. Unauthenticated.

---

## 4. Database Schema & Table Responsibilities

Database: `transaction_history_db`. Flyway migration: `V1__init_transaction_history_schema.sql`. `spring.jpa.hibernate.ddl-auto=validate`.

### 4.1 Table `transaction_history` (entity `persistence.entity.TransactionHistory`)
Purpose: the read model. One row per `payment_id`, built by merging events from up to four topics. Every column sourced from an event is nullable except `payment_id` and `status`, because a row can be created by whichever event arrives first.

| Column | Type | Notes |
|---|---|---|
| `id` | `UUID` | PK, `GenerationType.UUID` |
| `payment_id` | `UUID` | `NOT NULL`. Correlation key across all topics. Constraint `uk_transaction_history_payment_id UNIQUE`. |
| `payer_account_id` | `UUID` | From `payment.*` (`payerAccountId`) or `account.debited` (`accountId`) |
| `payee_account_id` | `UUID` | From `payment.*` (`payeeAccountId`) or `account.credited` (`accountId`) |
| `amount` | `NUMERIC(19,4)` | |
| `currency` | `VARCHAR(3)` | Only the payment events carry it |
| `status` | `VARCHAR(20)` | `NOT NULL`. `@Enumerated(STRING)` of `TransactionStatus`. |
| `failure_reason` | `TEXT` | Set by `payment.failed` |
| `debited_at` | `TIMESTAMP` | From `account.debited` |
| `credited_at` | `TIMESTAMP` | From `account.credited` |
| `completed_at` | `TIMESTAMP` | From `payment.completed` or `payment.failed` |
| `debit_ledger_id` | `UUID` | `ledgerEntryId` of the debit |
| `credit_ledger_id` | `UUID` | `ledgerEntryId` of the credit |
| `trace_id` | `VARCHAR(64)` | |
| `events_seen` | `VARCHAR(255)` | `NOT NULL DEFAULT ''`. Comma-separated event types (`payment.completed,account.debited,...`). Drives status derivation. |
| `created_at` | `TIMESTAMP` | `NOT NULL DEFAULT CURRENT_TIMESTAMP`. Set in `@PrePersist`. |
| `updated_at` | `TIMESTAMP` | `NOT NULL DEFAULT CURRENT_TIMESTAMP`. Set in `@PrePersist` / `@PreUpdate`. |
| `version` | `BIGINT` | `NOT NULL DEFAULT 0`. `@Version` (optimistic lock). |

Indexes:
- `uk_transaction_history_payment_id` (unique, on `payment_id`)
- `idx_txn_history_payer` on `(payer_account_id, created_at DESC)`
- `idx_txn_history_payee` on `(payee_account_id, created_at DESC)`
- `idx_txn_history_status` on `status`
- `idx_txn_history_created_at` on `created_at DESC`

### 4.2 Table `processed_event` (entity `persistence.entity.ProcessedEvent`)
Purpose: idempotency ledger. One row per `(payment_id, event_type)` that has been projected.

| Column | Type | Notes |
|---|---|---|
| `id` | `UUID` | PK, `GenerationType.UUID` |
| `event_id` | `UUID` | Nullable. Recorded for forward compatibility; not the dedupe key. |
| `payment_id` | `UUID` | `NOT NULL` |
| `event_type` | `VARCHAR(50)` | `NOT NULL`. One of `payment.completed`, `payment.failed`, `account.debited`, `account.credited`. |
| `topic` | `VARCHAR(100)` | `NOT NULL` |
| `partition_id` | `INTEGER` | Kafka partition |
| `offset_value` | `BIGINT` | Kafka offset |
| `processed_at` | `TIMESTAMP` | `NOT NULL DEFAULT CURRENT_TIMESTAMP`. Defaulted in `@PrePersist`. |

Constraint: `uk_processed_payment_event UNIQUE (payment_id, event_type)`. Indexes: `idx_processed_event_event_id` (not unique) and `idx_processed_event_payment_id`. The key is deliberately not `event_id`, which the migration comment explains: the unique key must work with fields that actually arrive. Neither table has a foreign key to the other.

### 4.3 Relationships, transactions, locking
- **JPA relationships:** none.
- **Transactions:** `TransactionProjector` methods (`onPaymentCompleted`, `onPaymentFailed`, `onAccountDebited`, `onAccountCredited`) are `@Transactional` (Spring). The row and the `processed_event` marker commit together, and the Kafka offset is acknowledged only afterwards. `TransactionHistoryQueryService` is `@Transactional(readOnly = true)` at class level.
- **Locking:** optimistic, `@Version Long version` on `TransactionHistory`. Two events for the same payment processed at the same time (from different partitions) conflict; the loser fails and the error handler retries it, re-reading the committed row. Two events that both try to insert the first row hit the unique constraint on `payment_id` instead, which is also retried. There is no pessimistic locking.
- **Repositories:** `TransactionHistoryRepository` (`findByPaymentId`, `existsByPaymentId`, JPQL `sumOutgoing`, `sumIncoming`, `countByStatusForAccount`, `countForAccount`, plus `JpaSpecificationExecutor`) and `ProcessedEventRepository` (`existsByPaymentIdAndEventType`, `findByPaymentIdAndEventType`, `findByPaymentId`, `existsByEventId`).

---

## 5. Configuration Details (`application.yml` & Environment)

One file: `src/main/resources/application.yml`. Test override: `src/test/resources/application-test.yml`.

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `server.port` | `8085` |
| `server.error.include-message` | `always` |
| `spring.application.name` | `transaction-history-service` |
| Active profile / virtual threads | none set |
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus,loggers` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled`, `readinessState.enabled` | `true`, `true` |
| `management.metrics.tags.application` | `${spring.application.name}` |
| `management.tracing.sampling.probability` | `1.0` |
| `logging.level.root` | `INFO` |
| `logging.level.com.payments.platform` | `DEBUG` |
| `logging.level.org.springframework.kafka` | `INFO` |

`logback-spring.xml`: JSON console logging (`LogstashEncoder`) with MDC keys `traceId`, `spanId`, `correlationId`, `paymentId` and a `service` field (this service uses `paymentId` where the others use `idempotencyKey`). Nothing in the module sets these MDC keys except the trace ids from tracing.

### 5.2 PostgreSQL / JPA / HikariCP / Flyway

| Property | Value |
|---|---|
| `spring.datasource.url` | `jdbc:postgresql://${DB_HOST:localhost}:${DB_PORT:5432}/${DB_NAME:transaction_history_db}` |
| `spring.datasource.username` | `${DB_USER:postgres}` |
| `spring.datasource.password` | `${DB_PASSWORD:postgres}` (the other services use `DB_PASS`) |
| `spring.datasource.driver-class-name` | `org.postgresql.Driver` |
| `spring.datasource.hikari.maximum-pool-size` | `10` |
| `spring.datasource.hikari.minimum-idle` | `2` |
| `spring.datasource.hikari.connection-timeout` | `20000` |
| `spring.jpa.database-platform` | `org.hibernate.dialect.PostgreSQLDialect` |
| `spring.jpa.hibernate.ddl-auto` | `validate` |
| `spring.jpa.properties.hibernate.jdbc.batch_size` | `50` |
| `spring.flyway.enabled` | `true` |
| `spring.flyway.baseline-on-migrate` | `true` |

### 5.3 Kafka

`application.yml`:

| Property | Value |
|---|---|
| `spring.kafka.bootstrap-servers` | `${KAFKA_BOOTSTRAP:localhost:9094}` |
| `spring.kafka.consumer.group-id` | `${KAFKA_GROUP_ID:transaction-history-service}` |
| `spring.kafka.consumer.auto-offset-reset` | `earliest` (so the read model can be rebuilt by resetting offsets and replaying) |
| `spring.kafka.consumer.enable-auto-commit` | `false` |
| `spring.kafka.listener.ack-mode` | `manual` |
| `spring.kafka.producer.*` | not set |

These Boot properties are not what the listeners use. The effective settings come from `kafka.KafkaConsumerConfig`, which builds its own factories (reading only `spring.kafka.bootstrap-servers` and `spring.kafka.consumer.group-id`):

| Setting | Value |
|---|---|
| `bootstrap.servers` | `spring.kafka.bootstrap-servers` |
| `group.id` | `spring.kafka.consumer.group-id` |
| `auto.offset.reset` | `earliest` (hard-coded) |
| `enable.auto.commit` | `false` |
| `key.deserializer` | `StringDeserializer` |
| `value.deserializer` | `ErrorHandlingDeserializer` delegating to `JsonDeserializer` |
| `spring.json.trusted.packages` | `*` |
| `spring.json.use.type.headers` | `false` |
| `spring.json.value.default.type` | the DTO class, per factory |
| Ack mode | `ContainerProperties.AckMode.MANUAL` |
| Error handler | `kafkaErrorHandler`: `DefaultErrorHandler` + `DeadLetterPublishingRecoverer`, `FixedBackOff(1000, 2)` |
| `RETRY_ATTEMPTS` / `RETRY_INTERVAL_MS` | `2` / `1000` (constants) |
| Non-retryable | `DeserializationException`, `InvalidEventException`, `IllegalArgumentException` |

Dead-letter producer (`dltProducerFactory`, `dltKafkaTemplate`): only `bootstrap.servers` is set. Key and value serializers are a `DelegatingByTypeSerializer` (`byte[]` to `ByteArraySerializer`, `String` to `StringSerializer`, `Object` to `JsonSerializer`). No `acks` or `retries` are configured, so Kafka client defaults apply.

Beans: `paymentCompletedListenerContainerFactory`, `paymentFailedListenerContainerFactory`, `accountDebitedListenerContainerFactory`, `accountCreditedListenerContainerFactory`, `dltProducerFactory`, `dltKafkaTemplate`, `kafkaErrorHandler`. `@EnableKafka` is on `TransactionHistoryServiceApplication`.

### 5.4 Metrics (`metrics.ProjectionMetrics`, exposed on `/actuator/prometheus`)

| Meter | Type | Tags |
|---|---|---|
| `txn.history.events.consumed` | Counter | `topic`, `result` (`applied`, `skipped_duplicate`, `failed`) |
| `txn.history.projection.duration` | Timer | `topic` |
| `txn.history.dlt.count` | Counter | `topic` (the comment says to alert when non-zero) |

### 5.5 Resilience, security, caching, custom properties
None, apart from the Kafka retry and dead-letter handling above. No `@ConfigurationProperties`, no Spring Security, no cache.

### 5.6 Test configuration (`application-test.yml`)
`jpa.hibernate.ddl-auto: validate`, `show-sql: false`, Flyway enabled, `kafka.consumer.group-id: transaction-history-service-test`, `auto-offset-reset: earliest`, `enable-auto-commit: false`, `listener.ack-mode: manual`, and quiet logging levels. The datasource and Kafka addresses are set per test class through `@DynamicPropertySource` in `support.KafkaPostgresTestBase`.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **CQRS (read side)** | whole module; `projection.TransactionProjector` (write path), `query.TransactionHistoryQueryService` and `api.TransactionHistoryController` (read path) | Separate denormalized store built from events; queries never touch payment or account databases. |
| **Event-driven projection / read model** | `projection.*`, `persistence.entity.TransactionHistory` | One row per payment, merged from four topics. |
| **Idempotent consumer** | `ProcessedEvent`, `ProcessedEventRepository`, `TransactionProjector.project` step 1, constraint `uk_processed_payment_event` | Dedupe on `(payment_id, event_type)`. |
| **Order-independent merge (commutative projection)** | `TransactionProjector.project`, `coalesce`, `TransactionHistory.recordEvent` / `hasSeen`, `deriveStatus` | Merge never overwrites a known value; status is recomputed from the set of events seen, so arrival order cannot change the result. |
| **Optimistic locking** | `TransactionHistory` `@Version` | Detects concurrent merges for the same payment; the Kafka retry resolves them. |
| **Retry + Dead Letter Topic** | `kafka.KafkaConsumerConfig.kafkaErrorHandler` (`DefaultErrorHandler`, `DeadLetterPublishingRecoverer`, `FixedBackOff`) | Retry transient failures, dead-letter poison messages to `<topic>.DLT`. |
| **Poison-pill protection** | `ErrorHandlingDeserializer` in `KafkaConsumerConfig` | Undeserializable payloads become a `DeserializationException`, which is dead-lettered. |
| **Ack-after-commit (manual offset commit)** | `PaymentEventConsumer.consume`, `AccountEventConsumer.consume` | Offsets are acknowledged only after the projector's transaction commits; exceptions propagate to the error handler. |
| **Specification** | `persistence.TransactionHistorySpecifications` (`involvesAccount`, `hasDirection`, `hasStatus`, `createdFrom`, `createdTo`) with `JpaSpecificationExecutor` | Builds the filtered query only from the filters supplied. |
| **DTO / Mapper** | `dto.*` (inbound), `api.TransactionResponse`, `TransactionPageResponse`, `TransactionSummaryResponse` (outbound), `TransactionHistoryQueryService.toResponse` | Manual mapping from entity to response, with account-relative direction. |
| **Builder** | `TransactionHistory`, `ProcessedEvent`, all DTOs and responses | Lombok `@Builder`. |
| **Factory method** | `projection.EventContext.of`, `EventType.fromWireName` | |
| **Observability** | `metrics.ProjectionMetrics` | Custom Micrometer counters and timer. |
| **Central exception handling** | `exception.GlobalExceptionHandler`, `TransactionNotFoundException`, `InvalidEventException` | |
| **Strategy-like per-type configuration** | `KafkaConsumerConfig.consumerFactoryFor`, `containerFactoryFor` | One factory per event type. |

Patterns **not** present: Saga, Transactional Outbox (this service only consumes), Circuit Breaker, Event Sourcing (the read model is a projection, not an event store, although replay from `earliest` is supported), pessimistic locking.

### Observations from reading the code
I found these by reading the source. I did not run the service or tests, and I changed no code.

1. **Out-of-date comments.** Several comments say payment-service sends no message key and no `eventId`, `status` or `occurredAt`. payment-service now sets the key to the payment id and sends `eventId`, `status`, `occurredAt` and `traceId` in the payload. The code handles both, but the documentation inside the code no longer matches the producers.
2. **Currency is only set by payment events.** Account events carry no currency, so a row built only from `account.*` events has a null `currency`. `TransactionSummaryResponse` sums amounts regardless of currency.
3. **Unknown URLs may return 500.** The catch-all `@ExceptionHandler(Exception.class)` also receives Spring's "no handler / no static resource" exception for unmapped paths, so a request to an unknown path would likely return 500 instead of 404. I did not run it.
4. **Unused Boot properties.** `spring.kafka.consumer.enable-auto-commit` and `spring.kafka.listener.ack-mode` are ignored because the custom factories set their own values; only `bootstrap-servers` and `group-id` are read.
5. **Dead-letter publishing config.** The DLT producer sets only `bootstrap.servers` (no `acks=all`, no retries). If publishing to the DLT fails, the record is retried by the container; I did not trace what happens after that.
6. **Replay and timestamps.** When `occurredAt` is missing, `debited_at`, `credited_at` and `completed_at` are set to the processing time, so a rebuilt read model has different timestamps. The payloads now include `occurredAt`, which removes this for new events.
7. **DLT'd records and offsets.** With manual acknowledgment, a record that was dead-lettered is not acknowledged by the listener. Whether its offset is committed later depends on `DefaultErrorHandler`'s commit-after-recovery setting, which the code does not set. A restart might re-deliver the record and dead-letter it again. I did not verify this.
8. **`events_seen` length.** It is a `VARCHAR(255)` list of event names; four events use well under that.
9. **Self-payments.** If payer and payee are the same account, `direction` resolves to `DEBIT` and the summary counts the payment on both sides.
10. **No authorization** on any endpoint, as the controller Javadoc states.
11. **Different env var names.** `DB_PASSWORD` here versus `DB_PASS` in payment-service and account-service; `KAFKA_BOOTSTRAP` here and in account-service versus `KAFKA_BOOTSTRAP_SERVERS` in payment-service.

---

## Tests (`src/test/java/com/payments/platform/transactionhistoryservice`)

| Class | Type | Covers (from `@DisplayName`) |
|---|---|---|
| `unit.projection.TransactionProjectorTest` | unit, parameterized | Final row is identical for every arrival order of the four events; redelivery is skipped; dedupe works without an `eventId` |
| `unit.query.TransactionHistoryQueryServiceTest` | unit | Payer sees `DEBIT`, payee sees `CREDIT`; direction null when the perspective account is not a party or is absent; partial rows are reported honestly |
| `integration.ProjectionIntegrationTest` | `@SpringBootTest` + Testcontainers | `payment.completed` gives a `COMPLETED` row; the five-field legacy payload still projects; `payment.failed` gives a `FAILED` row with a reason; all four topics stitch into one row; redelivery creates no second row or marker |
| `integration.DeadLetterIntegrationTest` | `@SpringBootTest` + Testcontainers | Malformed JSON is dead-lettered without blocking later records; an event with no correlation key is dead-lettered |
| `integration.TransactionHistoryServiceApplicationTests` | `@SpringBootTest` + Testcontainers | Context loads, schema validates, all four listeners register |
| `acceptance.TransactionHistoryAcceptanceTest` | `@SpringBootTest` (random port) + Testcontainers | Scrambled events give one stitched transaction queryable from both sides; partial transaction is `IN_PROGRESS`; direction filter; summary; an unprojected payment returns 404 with an explanatory message |
| `support.KafkaPostgresTestBase`, `support.EventFixtures` | test helpers | Shared Postgres and Kafka containers with `@DynamicPropertySource`; wire-format event fixtures |

I did not see tests for `TransactionHistorySpecifications` combinations, `GlobalExceptionHandler`, `ProjectionMetrics`, or concurrent-merge (optimistic lock) behavior.
