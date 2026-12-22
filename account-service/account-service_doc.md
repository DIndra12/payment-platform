# account-service

Technical documentation generated from the source in `account-service/`: `pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, `db/migration/V1` and `V2`, every class under `src/main/java`, and all tests plus `application-test.yml` and `application-integration-test.yml` under `src/test`. The parent `pom.xml` was read for inherited dependencies.

Base package: `com.payments.platform.accountservice`. Stack: Spring Boot 3.3.0, Java 21, servlet (Spring MVC) stack, port `8081`.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
account-service is the system of record for **account balances and the ledger**. It:

1. Stores accounts with a balance (`accounts`).
2. Applies debits and credits atomically and records each one as an immutable ledger row (`ledger_entries`).
3. Makes debit and credit idempotent per `(referenceId, entryType)`.
4. Writes an outbox event (`account.debited` or `account.credited`) in the same transaction as each ledger entry. A scheduled poller publishes those rows to Kafka.

### Bounded context
Money movement and balances. It does not know about payments, fraud or notifications. The only link to a payment is the `referenceId` field, which payment-service fills with the payment id. It owns its own database `account_db` with three tables: `accounts`, `ledger_entries`, `outbox_event`.

### Key dependencies

Declared in `account-service/pom.xml`:

| Dependency | Purpose |
|---|---|
| `spring-boot-starter-data-jpa`, `org.postgresql:postgresql` (runtime) | JPA / Hibernate, PostgreSQL driver |
| `flyway-core`, `flyway-database-postgresql` | Schema migrations |
| `spring-kafka` | `KafkaTemplate` for the outbox publisher |
| `micrometer-tracing-bridge-otel` | Trace id in MDC and logs |
| Test: `spring-boot-testcontainers`, `testcontainers` (`junit-jupiter`, `postgresql`, `kafka`), `spring-kafka-test` | Test infrastructure |

Inherited from the parent `pom.xml`: `spring-boot-starter-web`, `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder`, `micrometer-registry-prometheus`, `lombok` (optional), `spring-boot-starter-test`.

Not present: OpenFeign, Resilience4j, Spring Security, Redis, Kafka listeners.

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls

| Caller | Call |
|---|---|
| payment-service (`client.AccountClient`) | `POST /api/v1/accounts/{accountId}/debit` and `POST /api/v1/accounts/{accountId}/credit`. The body is `{amount, referenceId}`, with `referenceId` = payment id. |
| api-gateway-service | Routes `/api/v1/accounts/**` to `ACCOUNT_SERVICE_URL` (default `http://localhost:8081`). The gateway lets `POST /api/v1/accounts/<hex-id>` through without a JWT. |
| External clients / curl directly | All four endpoints in section 3 (no auth enforced here) |
| Monitoring / Kubernetes | Actuator endpoints |

### Outbound calls
None. The module has no `RestTemplate`, `WebClient` or `OpenFeign` code, and so no timeouts or fallbacks. Its only outbound traffic is to PostgreSQL and Kafka.

### Kafka event flows

**Consumed topics:** none. No `@KafkaListener` and no `spring.kafka.consumer.*` properties.

**Produced topics:** published by `outbox.OutboxPublisher` through `OutboxSenderKafkaAdapter` (`KafkaTemplate<String,String>`). The topic equals `outbox_event.event_type`.

| Topic | Partition key | Trigger | Producer code |
|---|---|---|---|
| `account.debited` | `outbox_event.aggregate_id` = the **account id** (string) | A new debit ledger entry is created in `AccountService.debit` | `LedgerEventPublisher.publishDebited` |
| `account.credited` | account id | A new credit ledger entry is created in `AccountService.credit` | `LedgerEventPublisher.publishCredited` |

A retried debit or credit that hits the idempotent early return does **not** emit another event.

Payload (a `LinkedHashMap` serialized to `JsonNode`, sent as a JSON string by a `StringSerializer`):

| Field | Type | Notes |
|---|---|---|
| `eventId` | String (random UUID) | Consumer dedupe key |
| `referenceId` | UUID | The payment id. The only field a read model can use to correlate with the payment. |
| `accountId` | UUID | |
| `ledgerEntryId` | UUID | `ledger_entries.id` |
| `amount` | number (BigDecimal) | |
| `entryType` | String | `DEBIT` or `CREDIT` |
| `occurredAt` | String | `ISO_LOCAL_DATE_TIME`, no zone suffix |
| `traceId` | String or null | `MDC.get("traceId")` |

No currency is emitted, because neither the request DTOs nor the `accounts` table carry one.

Ordering note (from the code comments): the key is the account id, so the debit and credit legs of one payment go to different partitions and can be consumed in any order. Consumers must be order-independent.

---

## 3. Offered APIs (REST / Gateway Endpoints)

One `@RestController`: `api.AccountController`, `@RequestMapping("/api/v1/accounts")`. Errors are handled by `exception.GlobalExceptionHandler` (`@RestControllerAdvice`).

### 3.1 Endpoints

| # | Method and path | Purpose |
|---|---|---|
| 1 | `POST /api/v1/accounts/{accountId}` | Create an account (idempotent) |
| 2 | `POST /api/v1/accounts/{accountId}/debit` | Debit an account |
| 3 | `POST /api/v1/accounts/{accountId}/credit` | Credit an account |
| 4 | `GET /api/v1/accounts/{accountId}/balance` | Read account and balance |

`accountId` is a `UUID` path variable in every endpoint. A value that is not a UUID causes a type-mismatch exception, which the catch-all handler turns into 500 (see observations).

The README also documents `GET /api/v1/accounts/{accountId}/ledger`. **That endpoint does not exist in this module.**

Auth for all four: none in this service. The API gateway requires a JWT for all except `POST /api/v1/accounts/<hex-id>`.

### 3.2 `POST /api/v1/accounts/{accountId}`: create account
- Request: no body, no headers needed.
- `201 Created` with `AccountResponse` if the account was newly created. Name `Account-<accountId>`, balance `0`.
- `200 OK` with `AccountResponse` if the account already exists (unchanged).

### 3.3 `POST /api/v1/accounts/{accountId}/debit`
Body `DebitRequest` (`@Valid`):

| Field | Type | Validation |
|---|---|---|
| `amount` | `BigDecimal` | `@NotNull` ("Debit amount cannot be null"), `@Positive` ("Debit amount must be greater than 0") |
| `referenceId` | `UUID` | `@NotNull` ("Reference ID cannot be null") |

| Status | Condition | Body |
|---|---|---|
| `200` | Debit applied, or the same `referenceId` was already debited (returns the original entry) | `LedgerResponse` |
| `400` | Validation failure | `{timestamp, status, error:"Validation Failed", details:{field:message}}` |
| `400` | `InsufficientBalanceException` ("Insufficient funds for account <id>") | `{timestamp, status, error:"Bad Request", message}` |
| `404` | `AccountNotFoundException` ("Account not found: <id>") | `{timestamp, status, error:"Not Found", message}` |
| `500` | Anything else, with message "An unexpected error occurred" | same shape |

### 3.4 `POST /api/v1/accounts/{accountId}/credit`
Body `CreditRequest` (`@Valid`): same fields and validation as `DebitRequest`, with messages "Credit amount cannot be null", "Credit amount must be greater than 0", "Reference ID cannot be null". Responses are the same as for debit, except there is no insufficient-balance case.

### 3.5 `GET /api/v1/accounts/{accountId}/balance`
- `200` with `AccountResponse`.
- `404` if the account does not exist.

### 3.6 Response DTOs

| DTO | Fields |
|---|---|
| `AccountResponse` | `UUID id`, `String ownerName`, `BigDecimal balance` (static `from(Account)`) |
| `LedgerResponse` | `UUID id`, `UUID accountId`, `BigDecimal amount`, `String entryType`, `UUID referenceId`, `LocalDateTime createdAt` (static `from(LedgerEntry)`) |

Note the balance response field is `id`, not `accountId` as the README example shows.

### 3.7 Actuator
`management.endpoints.web.exposure.include = health,info,metrics,prometheus,loggers`. `/actuator/health` shows details and has liveness and readiness probes. All are unauthenticated, including `/actuator/loggers`.

---

## 4. Database Schema & Table Responsibilities

Database: `account_db`. Flyway migrations in `src/main/resources/db/migration`. `spring.jpa.hibernate.ddl-auto=validate`.

### 4.1 Migrations

| Version | File | Effect |
|---|---|---|
| V1 | `V1__init_account_schema.sql` | Creates `accounts` and `ledger_entries`, and **seeds two accounts** |
| V2 | `V2__create_outbox.sql` | Creates `outbox_event` and the partial index `idx_outbox_event_published` |

Seed data (V1): `11111111-1111-1111-1111-111111111111` (John Doe, balance `10000.00`) and `22222222-2222-2222-2222-222222222222` (Jane Smith, `5000.00`). These are the accounts used in the README's examples and in `AccountBalanceAcceptanceTest`. The seed runs in every environment.

### 4.2 Table `accounts` (entity `ledger.Account`)
Purpose: current balance per account.

| Column | Type | Notes |
|---|---|---|
| `id` | `UUID` | PK. `@GeneratedValue(strategy = GenerationType.UUID)`, but `createAccount` assigns the id explicitly. |
| `owner_name` | `VARCHAR(100)` | `NOT NULL` |
| `balance` | `NUMERIC(19,4)` | `NOT NULL` |
| `version` | `BIGINT` | `NOT NULL DEFAULT 0`. `@Version`, used for optimistic locking. |

No check constraint prevents a negative balance; the rule is enforced in `AccountService.debit`. No currency column.

### 4.3 Table `ledger_entries` (entity `ledger.LedgerEntry`)
Purpose: append-only record of every balance movement, and the idempotency record for debit and credit.

| Column | Type | Notes |
|---|---|---|
| `id` | `UUID` | PK. Assigned by the code (`UUID.randomUUID()`). |
| `account_id` | `UUID` | `NOT NULL`. **No foreign key** to `accounts(id)`. |
| `amount` | `NUMERIC(19,4)` | `NOT NULL` |
| `entry_type` | `VARCHAR(10)` | `NOT NULL`. `@Enumerated(EnumType.STRING)` of `EntryType` (`DEBIT`, `CREDIT`). |
| `reference_id` | `UUID` | `NOT NULL`. The payment id. |
| `created_at` | `TIMESTAMP` | `NOT NULL`. Set by the application (`LocalDateTime.now()`). |

Constraint: `uk_reference_entry_type UNIQUE(reference_id, entry_type)`. The entity repeats it as `@UniqueConstraint(columnNames = {"reference_id","entry_type"})`. Indexes: PK and the unique constraint's index. No index on `account_id`.

### 4.4 Table `outbox_event` (entity `outbox.OutboxEvent`)
Purpose: transactional outbox for `account.debited` / `account.credited`.

| Column | Type | Notes |
|---|---|---|
| `id` | `BIGSERIAL` | PK. `GenerationType.IDENTITY`. |
| `aggregate_id` | `VARCHAR(255)` | `NOT NULL`. Account id, used as the Kafka key. |
| `aggregate_type` | `VARCHAR(255)` | `NOT NULL`. `"account"`. |
| `event_type` | `VARCHAR(255)` | `NOT NULL`. Doubles as the Kafka topic. |
| `payload` | `JSONB` | `NOT NULL`. `JsonNode` mapped with `@JdbcTypeCode(SqlTypes.JSON)`, `@Convert(JsonNodeConverter)`, `columnDefinition="jsonb"`. |
| `created_at` | `TIMESTAMP` | Default `CURRENT_TIMESTAMP` |
| `published` | `BOOLEAN` | Default `FALSE` |

Index: `idx_outbox_event_published ON outbox_event(published) WHERE published = FALSE` (partial index for the poller query). Published rows are never deleted.

### 4.5 Relationships, transactions, locking
- **JPA relationships:** none. `LedgerEntry.accountId` is a plain `UUID`, not a `@ManyToOne`.
- **Transactions:** `AccountService` uses Spring's `org.springframework.transaction.annotation.Transactional`:
  - `debit`, `credit` and `createAccount`: read-write. The balance update, the ledger insert and the outbox insert commit together.
  - `getAccount` and `findAccount`: `readOnly = true`.
  - `OutboxPublisher.publishEvents` has no transaction; each `repository.save` commits on its own.
- **Locking:** optimistic, through `@Version Long version` on `Account`. There is no pessimistic locking and no retry on `ObjectOptimisticLockingFailureException`. Two concurrent debits on the same account will have one fail on commit.
- **Idempotency storage:** `findByReferenceIdAndEntryType` before the write, backed by the unique constraint.
- **JPA scanning:** `AccountServiceApplication` uses explicit `@EnableJpaRepositories({...persistence, ...outbox})` and `@EntityScan({...ledger, ...outbox})`.

---

## 5. Configuration Details (`application.yml` & Environment)

One file: `src/main/resources/application.yml`. Test files: `src/test/resources/application-test.yml` and `application-integration-test.yml`.

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `spring.application.name` | `account-service` |
| `server.port` | `8081` |
| `server.error.include-message` | `always` |
| `server.error.include-binding-errors` | `always` |
| Active profile / virtual threads | none set |
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus,loggers` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled`, `readinessState.enabled` | `true`, `true` |
| `management.metrics.tags.application` | `${spring.application.name}` |
| `management.tracing.sampling.probability` | `1.0` |
| `logging.level.root`, `logging.level.com.payments.platform` | `INFO`, `DEBUG` |

`logback-spring.xml`: JSON console logging with `LogstashEncoder` and MDC keys `traceId`, `spanId`, `correlationId`, `idempotencyKey`, plus a `service` field. Nothing in this module sets `correlationId` or `idempotencyKey`.

### 5.2 PostgreSQL / JPA / HikariCP / Flyway

| Property | Value |
|---|---|
| `spring.datasource.url` | `jdbc:postgresql://${DB_HOST:localhost}:${DB_PORT:5432}/${DB_NAME:account_db}` (no `SPRING_DATASOURCE_URL` override, unlike payment-service) |
| `spring.datasource.username` / `password` | `${DB_USER:postgres}` / `${DB_PASS:postgres}` |
| `spring.datasource.driver-class-name` | `org.postgresql.Driver` |
| `spring.datasource.hikari.maximum-pool-size` | `10` |
| `spring.datasource.hikari.minimum-idle` | `2` |
| `spring.datasource.hikari.connection-timeout` | `20000` |
| `spring.jpa.database-platform` | `org.hibernate.dialect.PostgreSQLDialect` |
| `spring.jpa.hibernate.ddl-auto` | `validate` |
| `spring.jpa.show-sql` | `false` |
| `spring.jpa.properties.hibernate.format_sql` | `false` |
| `spring.jpa.properties.hibernate.jdbc.batch_size` | `50` |
| `spring.flyway.enabled` | `true` |
| `spring.flyway.baseline-on-migrate` | `true` |

### 5.3 Kafka

| Property | Value |
|---|---|
| `spring.kafka.bootstrap-servers` | `${KAFKA_BOOTSTRAP:localhost:9094}`. The env var name differs from payment-service, which uses `KAFKA_BOOTSTRAP_SERVERS`. |
| `spring.kafka.producer.key-serializer` | `org.apache.kafka.common.serialization.StringSerializer` |
| `spring.kafka.producer.value-serializer` | `org.apache.kafka.common.serialization.StringSerializer` (must stay a string serializer; the payload is already JSON) |
| `spring.kafka.producer.acks` | `all` |
| `spring.kafka.producer.retries` | `3` |
| Consumer properties, `spring.json.trusted.packages`, DLQ / error handlers | none (no consumers) |
| Poll interval | hard-coded `@Scheduled(fixedDelay = 5000)` in `OutboxPublisher` |
| Publisher on/off switch | none. Unlike payment-service, `OutboxPublisher` has no `@ConditionalOnProperty`, so it also runs in tests. |

### 5.4 Resilience, security, caching, custom properties
- Resilience4j / retry / circuit breaker / timeouts: none (no outbound HTTP).
- Security: none.
- Caching / Redis: none.
- `@ConfigurationProperties`: none.
- `@EnableScheduling` on `AccountServiceApplication` runs the outbox poller.

### 5.5 Test configuration
- `application-test.yml`: Hikari pool 5/2, `ddl-auto: validate`, `format_sql: true`, `batch_size: 20`, `flyway.enabled: true`, `logging.level.root: WARN`, `server.port: 0`. The datasource URL is left to `@ServiceConnection`.
- `application-integration-test.yml`: imports `application-test.yml`, sets Testcontainers service-connection settings (`postgres:16-alpine`, database `accountdb`, user `testuser`), a `jdbc:tc:postgresql:16-alpine:///accountdb` URL, and `spring.kafka.bootstrap-servers: ${spring.embedded.kafka.brokers:localhost:9092}`. I found no test in this module that activates the `integration-test` profile.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **Transactional Outbox** | `outbox.LedgerEventPublisher`, `OutboxEvent`, `OutboxEventRepository`, `OutboxPublisher`, `OutboxSender`, `OutboxSenderKafkaAdapter`, `JsonNodeConverter`; migration V2 | The event row is inserted inside `AccountService.debit/credit`'s transaction. A poller publishes later. Unlike payment-service, an outbox insert failure is **not** swallowed, so it rolls back the ledger write. |
| **Idempotency (natural key)** | `AccountService.debit/credit`, `LedgerEntryRepository.findByReferenceIdAndEntryType`, constraint `uk_reference_entry_type` | A repeated `referenceId` returns the original `LedgerResponse` and emits no new event. |
| **Optimistic locking** | `ledger.Account` `@Version` | Detects concurrent updates to a balance. |
| **Ledger / append-only journal** | `ledger.LedgerEntry`, `EntryType` | Every movement is a row; balances are updated alongside. Corrections would need new entries (no update or delete code exists). |
| **Adapter / Port** | `OutboxSender` (port), `OutboxSenderKafkaAdapter` | Isolates Kafka from the publisher. |
| **Domain exceptions + central handler** | `exception.AccountNotFoundException`, `InsufficientBalanceException`, `GlobalExceptionHandler` (`@RestControllerAdvice`) | Maps domain errors to 404 and 400. |
| **DTO / Mapper (static factory)** | `api.AccountResponse.from`, `api.LedgerResponse.from`, `DebitRequest`, `CreditRequest` | Entity-to-DTO mapping by static factories. |
| **Builder** | `Account`, `LedgerEntry`, `AccountResponse`, `LedgerResponse` (Lombok `@Builder`) | |
| **Repository** | `persistence.AccountRepository`, `LedgerEntryRepository`, `outbox.OutboxEventRepository` | Spring Data JPA. |
| **Attribute converter** | `outbox.JsonNodeConverter` | `JsonNode` to `jsonb` column. |
| **Event-carried state / dedupe key** | `eventId`, `referenceId`, `ledgerEntryId` in the payload | Lets consumers dedupe and correlate. |
| **Constructor injection** | `AccountService`, `AccountController`, `LedgerEventPublisher`, `OutboxPublisher` | Explicit constructors, no field injection. |

Patterns **not** present: Saga (account-service is a participant; payment-service orchestrates), Circuit Breaker / Retry, Strategy, Factory (beyond static factories), Specification, Event Sourcing (the ledger is journal-like but balances are stored, not derived), CQRS.

### Observations from reading the code
I found these by reading the source. I did not run the service or tests, and I changed no code.

1. **Catch-all handler hides client errors.** `GlobalExceptionHandler.handleGenericException(Exception)` returns 500 for every exception without a specific handler. That includes malformed JSON, a non-UUID `accountId`, a missing body, `ObjectOptimisticLockingFailureException` and `DataIntegrityViolationException`. Those should normally be 400, 409 or a retry. It also does not log the exception.
2. **No retry on optimistic-lock conflicts.** Two simultaneous debits or credits on one account (for example a busy merchant account) make one request fail with 500. payment-service will then mark that payment `FAILED`.
3. **Idempotency race.** Two concurrent requests with the same `referenceId` can both pass the lookup. The loser violates `uk_reference_entry_type` and gets a generic 500.
4. **Idempotency ignores the account and amount.** The lookup uses only `(referenceId, entryType)`. A replay with a different `accountId` or `amount` returns the first entry silently.
5. **Seed accounts run everywhere.** V1 inserts two accounts with real balances (`10000.00`, `5000.00`) into every environment, including production.
6. **No ledger read endpoint** even though the README documents `GET /api/v1/accounts/{accountId}/ledger`.
7. **No foreign key and no index on `ledger_entries.account_id`.** Account-level ledger queries would scan the table.
8. **Outbox send is not confirmed.** `kafkaTemplate.send` is asynchronous and its result is not checked, so `published=true` is saved even if the broker later rejects the message. `OutboxPublisher`'s `try/catch` only catches synchronous failures (for example the Kafka client being unable to fetch metadata). With more than one instance, the same rows can be published twice (no `SKIP LOCKED`). Consumers should dedupe on `eventId`.
9. **No cleanup of published outbox rows.**
10. **Different env var name for Kafka** (`KAFKA_BOOTSTRAP` here vs `KAFKA_BOOTSTRAP_SERVERS` in payment-service), and no `SPRING_DATASOURCE_URL` override. This may bite container deployments that set one shared set of variables.
11. **`createAccount` is open.** Anyone who can reach the service can create an account by id; the gateway deliberately skips the JWT check for this path (a comment in the gateway says it is for end-to-end test setup).
12. **Negative-balance protection is application-level only.** No database `CHECK (balance >= 0)`.
13. **`@GeneratedValue` plus assigned ids.** `Account.id` is annotated with `GenerationType.UUID`, but `createAccount` supplies the id. This works because `save()` is given an id and a null `version`, which Spring Data treats as new; I did not run it.
14. **No auth** on any endpoint, including `/actuator/loggers`.
15. **Acceptance test depends on seed data**, and `AccountBalanceAcceptanceTest` has no `@ActiveProfiles`, so the outbox poller starts against the default Kafka address.

---

## Tests (`src/test/java/com/payments/platform/accountservice`)

| Class | Type | Covers |
|---|---|---|
| `unit.api.AccountControllerCreateAccountTest` | unit (Mockito) | `createAccount` returns 201 for a new account; 200 and no re-creation for an existing one |
| `unit.api.DebitCreditRequestValidationTest` | unit (Bean Validation) | `DebitRequest` and `CreditRequest`: valid, null / zero / negative amount, null `referenceId` |
| `integration.AccountServiceApplicationTests` | `@SpringBootTest` + Testcontainers `postgres:16-alpine` (profile `test`) | Context loads and Flyway migrations validate |
| `acceptance.AccountBalanceAcceptanceTest` | `@SpringBootTest` (random port) + Postgres | `GET /api/v1/accounts/1111…/balance` returns 200, `id` as sent, balance `10000.0` (relies on the V1 seed) |

Not covered by tests: `AccountService.debit/credit` (insufficient funds, idempotent replay, optimistic-lock conflicts), `GlobalExceptionHandler`, `LedgerEventPublisher`, `OutboxPublisher`. The Testcontainers Kafka and `spring-kafka-test` dependencies are declared but no test in this module uses them.
