# notification-service

Technical documentation generated from the source in `notification-service/`: `pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, `db/migration/V1__init_notification_schema.sql`, every class under `src/main/java`, and all tests plus `application-test.yml` under `src/test`. The parent `pom.xml` was read for inherited dependencies.

Base package: `com.payments.platform.notificationservice`. Stack: Spring Boot 3.3.0, Java 21, servlet (Spring MVC) stack, port `8084`.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
notification-service turns payment outcome events into user notifications. It listens to `payment.completed` and `payment.failed` on Kafka, builds a message for the payer, "sends" it, and records the result in a table (`notification_log`). Sending is a mock: the code only writes log lines (there is no email or SMS integration).

### Bounded context
Notification delivery and its audit trail. It has no REST API of its own and no knowledge of accounts or balances. It is a pure event consumer, with its own database `notification_db` and one table, `notification_log`.

### Key dependencies

Declared in `notification-service/pom.xml`:

| Dependency | Purpose |
|---|---|
| `spring-boot-starter-web` (also inherited), `spring-boot-starter-validation`, `spring-boot-starter-actuator` | Web server, validation, health and metrics |
| `spring-boot-starter-data-jpa`, `org.postgresql:postgresql` (runtime) | JPA, PostgreSQL driver |
| `flyway-core`, `flyway-database-postgresql` | Schema migration |
| `spring-kafka` | Kafka consumers |
| `micrometer-tracing-bridge-otel` | Trace id in logs |
| Test: `spring-boot-starter-test`, `spring-kafka-test`, `spring-boot-testcontainers`, `testcontainers` (`junit-jupiter`, `postgresql`, `kafka`), `awaitility` | Testing |

Inherited from the parent: `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder`, `micrometer-registry-prometheus`, `lombok`.

Build differences from the other services (declared in this module's `pom.xml`):
- `maven-compiler-plugin` with Lombok `1.18.34` as an annotation processor.
- `jacoco-maven-plugin` 0.8.11 with a `check` execution: bundle line coverage at least 90% and branch coverage at least 85%. It excludes `**/dto/**`, `**/entity/**`, `NotificationServiceApplication` and `KafkaConsumerConfig`.
- `maven-surefire-plugin` 3.2.5 runs `**/*Test.java` and excludes `**/*IntegrationTest.java` and `**/*AcceptanceTest.java`; `maven-failsafe-plugin` 3.2.5 runs those two patterns.
- Profiles `all-tests` (no Surefire excludes) and `ci-fast` (skips integration tests and Failsafe).

Not present: OpenFeign, Resilience4j, Spring Security, Redis, any REST controller.

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls

| Caller | Call |
|---|---|
| payment-service (indirectly) | Publishes `payment.completed` and `payment.failed` through its outbox |
| api-gateway-service | Has a route `/api/v1/notifications/**` to `NOTIFICATION_SERVICE_URL` (default `http://localhost:8084`). **This service has no controller, so every request on that route returns 404.** |
| Monitoring / Kubernetes | `/actuator/health`, `/actuator/info`, `/actuator/metrics`, `/actuator/prometheus` |

### Outbound calls
None. No `RestTemplate`, `WebClient` or `OpenFeign`, so no URLs, timeouts or fallbacks. `NotificationService.sendNotification` only logs and sleeps 100 ms (`Thread.sleep(100)`) to simulate a network call. `MockNotificationSender` only logs.

### Kafka event flows

#### Consumed topics

| # | Topic | Consumer group | Listener | Container factory | Action |
|---|---|---|---|---|---|
| 1 | `payment.completed` | `notification-service` | `kafka.PaymentEventConsumer.consumePaymentCompleted` | `paymentCompletedListenerContainerFactory` | `NotificationService.handlePaymentCompleted`: dedupe on `eventId`, write `notification_log` (PENDING, then SENT), acknowledge |
| 2 | `payment.failed` | `notification-service` | `kafka.PaymentEventConsumer.consumePaymentFailed` | `paymentFailedListenerContainerFactory` | `NotificationService.handlePaymentFailed`: same flow with type `PAYMENT_FAILED` |
| 3 | `payment.completed` | `notification-sender` | `consumers.PaymentCompletedConsumer.consume` | `paymentCompletedListenerContainerFactory` | `NotificationSender.sendNotification` (`MockNotificationSender`): logs the payment. **No database write and no acknowledgment.** |

Listeners 1 and 3 are in different consumer groups, so **each `payment.completed` message is processed twice**: once by the real handler (listener 1) and once by the mock sender (listener 3).

Payload `PaymentCompletedEvent` (`dto`, Lombok `@Data @Builder @NoArgsConstructor @AllArgsConstructor`), matching payment-service's outbox payload:

| Field | Type |
|---|---|
| `eventId` | `UUID` |
| `paymentId` | `UUID` |
| `payerAccountId` | `UUID` |
| `payeeAccountId` | `UUID` |
| `amount` | `BigDecimal` |
| `currency` | `String` |
| `status` | `String` |
| `occurredAt` | `LocalDateTime` |
| `traceId` | `String` |

`PaymentFailedEvent` has the same fields plus `String failureReason`.

Deserialization (in `kafka.KafkaConsumerConfig`): the key uses `StringDeserializer`. The value uses `ErrorHandlingDeserializer` wrapping `JsonDeserializer`, with `JsonDeserializer.USE_TYPE_INFO_HEADERS=false` and a default value type per topic (`PaymentCompletedEvent` or `PaymentFailedEvent`), because payment-service sends raw JSON strings without type headers. Offset commits are manual (`enable.auto.commit=false`, `AckMode.MANUAL`).

Business actions: the message text and recipient are built as follows.
- Completed: subject "Payment Completed Successfully", message "Your payment of {amount} {currency} has been successfully completed. Payment ID: {paymentId}".
- Failed: subject "Payment Failed", message "Your payment of {amount} {currency} has failed. Reason: {failureReason}. Payment ID: {paymentId}".
- Recipient in both cases is a mock: `{payerAccountId}@example.com`.

The payee is never notified.

Error handling: `KafkaConsumerConfig.errorHandler()` is a `DefaultErrorHandler` whose recoverer only logs the failed record (topic, partition, offset). The comments say "Route errors to DLT", but **no dead-letter topic is configured**. `DefaultErrorHandler` with its default back-off retries a failing record before the recoverer runs; I did not set or verify the exact retry count.

#### Produced topics
None. `spring.kafka.producer.*` is configured in `application.yml` (with a `JsonSerializer` and a `spring.json.type.mapping`), but there is no `KafkaTemplate` use in the main code. Producers appear only in test code (`TestKafkaConfig`).

---

## 3. Offered APIs (REST / Gateway Endpoints)

The module has no `@RestController` and no REST endpoints besides Actuator.

| Path | Notes |
|---|---|
| `/actuator/health` | `show-details: always`; liveness and readiness probes enabled |
| `/actuator/info` | |
| `/actuator/metrics` | |
| `/actuator/prometheus` | Via the inherited `micrometer-registry-prometheus` |

Auth: none. `loggers` is not exposed here (unlike payment-service, account-service and fraud-service).

The gateway route `/api/v1/notifications/**` has no backend implementation in this service.

---

## 4. Database Schema & Table Responsibilities

Database: `notification_db`. Flyway migration: `V1__init_notification_schema.sql`. `spring.jpa.hibernate.ddl-auto=validate`.

### 4.1 Table `notification_log` (entity `entity.NotificationLog`)
Purpose: one row per processed payment event. It is both the audit record of what was sent and the dedupe store for event consumption.

| Column | Type | Notes |
|---|---|---|
| `id` | `UUID` | PK. `@GeneratedValue(strategy = GenerationType.UUID)`. |
| `event_id` | `UUID` | `NOT NULL UNIQUE`. The `eventId` from the Kafka payload; used for idempotency. |
| `payment_id` | `UUID` | `NOT NULL`. The payment the notification refers to. |
| `notification_type` | `VARCHAR(50)` | `NOT NULL`. `@Enumerated(EnumType.STRING)` of `NotificationType`: `PAYMENT_COMPLETED`, `PAYMENT_FAILED`. |
| `recipient` | `VARCHAR(255)` | `NOT NULL`. Mock address, or `"unknown"` for failed notifications. |
| `subject` | `VARCHAR(500)` | Nullable |
| `message` | `TEXT` | `NOT NULL` |
| `status` | `VARCHAR(20)` | `NOT NULL`. `@Enumerated(EnumType.STRING)` of `NotificationStatus`: `PENDING`, `SENT`, `FAILED`. |
| `sent_at` | `TIMESTAMP` | Nullable. Set when status becomes `SENT`. |
| `created_at` | `TIMESTAMP` | `NOT NULL DEFAULT CURRENT_TIMESTAMP`. Set by `@PrePersist`; `updatable = false`. |
| `updated_at` | `TIMESTAMP` | `NOT NULL DEFAULT CURRENT_TIMESTAMP`. Set by `@PrePersist` and `@PreUpdate`. |
| `error_message` | `TEXT` | Nullable. Exception message for `FAILED` rows. |
| `retry_count` | `INTEGER` | `NOT NULL DEFAULT 0`. `@Builder.Default` 0. Never incremented by the main code. |

Indexes (migration V1):
- `idx_notification_log_payment_id` on `payment_id`
- `idx_notification_log_event_id` on `event_id` (redundant: the `UNIQUE` constraint already creates an index)
- `idx_notification_log_status` on `status`
- `idx_notification_log_created_at` on `created_at DESC`

Foreign keys: none. `payment_id` refers to payment-service by convention only.

### 4.2 Relationships, transactions, locking
- **JPA relationships:** none.
- **Transactions:** `NotificationService.handlePaymentCompleted` and `handlePaymentFailed` use Spring's `@Transactional`. The Kafka listeners themselves are not transactional.
- **Locking:** none (no `@Version`, no pessimistic locks). Duplicate processing is prevented by `existsByEventId` plus the unique constraint on `event_id`.
- **Repository:** `repository.NotificationLogRepository extends JpaRepository<NotificationLog, UUID>` with `findByEventId(UUID)` and `existsByEventId(UUID)`.

---

## 5. Configuration Details (`application.yml` & Environment)

One file: `src/main/resources/application.yml`. Test override: `src/test/resources/application-test.yml`. Nothing in the file uses `${ENV:default}` placeholders, so **all values are hard-coded** and can only be overridden through Spring's generic mechanisms (environment variables such as `SPRING_DATASOURCE_URL`, or command-line arguments).

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `server.port` | `8084` |
| `spring.application.name` | `notification-service` |
| Active profile / virtual threads | none set |
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled`, `readinessState.enabled` | `true`, `true` |
| `management.metrics.tags.application` | `${spring.application.name}` |
| `management.tracing.sampling.probability` | `1.0` |
| `logging.level.com.payments.platform.notificationservice` | `INFO` |
| `logging.level.org.springframework.kafka` | `INFO` |
| `logging.pattern.console` | `'%d{yyyy-MM-dd HH:mm:ss} - %msg%n'` |

`logback-spring.xml` configures JSON console logging (`LogstashEncoder`, MDC keys `traceId`, `spanId`, `correlationId`, `idempotencyKey`, field `service`), root `INFO`, `com.payments.platform` at `DEBUG`. Spring Boot's `logging.pattern.console` setting does not apply to the Logstash encoder, and the `DEBUG` logger there overrides the `INFO` level in the YAML for this package. Which of the two wins in practice I did not verify.

### 5.2 PostgreSQL / JPA / HikariCP / Flyway

| Property | Value |
|---|---|
| `spring.datasource.url` | `jdbc:postgresql://localhost:5432/notification_db` |
| `spring.datasource.username` | `postgres` |
| `spring.datasource.password` | `postgres` |
| `spring.datasource.driver-class-name` | `org.postgresql.Driver` |
| HikariCP | no `spring.datasource.hikari.*` settings (library defaults) |
| `spring.jpa.hibernate.ddl-auto` | `validate` |
| `spring.jpa.show-sql` | `true` |
| `spring.jpa.properties.hibernate.format_sql` | `true` |
| `spring.flyway.enabled` | `true` |
| `spring.flyway.baseline-on-migrate` | `true` |

### 5.3 Kafka

`application.yml`:

| Property | Value |
|---|---|
| `spring.kafka.bootstrap-servers` | `localhost:9094` |
| `spring.kafka.consumer.group-id` | `notification-service` |
| `spring.kafka.consumer.auto-offset-reset` | `earliest` |
| `spring.kafka.consumer.key-deserializer` | `org.apache.kafka.common.serialization.StringDeserializer` |
| `spring.kafka.consumer.value-deserializer` | `org.springframework.kafka.support.serializer.JsonDeserializer` |
| `spring.kafka.producer.key-serializer` | `org.apache.kafka.common.serialization.StringSerializer` |
| `spring.kafka.producer.value-serializer` | `org.springframework.kafka.support.serializer.JsonSerializer` |
| `spring.kafka.producer.properties.spring.json.trusted.packages` | `"*"` |
| `spring.kafka.producer.properties.spring.json.type.mapping` | `payment-completed:...dto.PaymentCompletedEvent,payment-failed:...dto.PaymentFailedEvent` |
| `spring.kafka.listener.ack-mode` | `manual` |

Effective consumer settings come from `kafka.KafkaConsumerConfig`, which builds its own consumer factories and does not use the Spring Boot consumer properties above except for two `@Value` reads:

| Setting | Value |
|---|---|
| `bootstrap.servers` | `@Value("${spring.kafka.bootstrap-servers}")` |
| `group.id` | `@Value("${spring.kafka.consumer.group-id}")`. Overridden by the `groupId` in each `@KafkaListener` (`notification-service`, `notification-sender`). |
| `auto.offset.reset` | `earliest` (hard-coded) |
| `enable.auto.commit` | `false` |
| `key.deserializer` | `StringDeserializer` |
| `value.deserializer` | `ErrorHandlingDeserializer` delegating to `JsonDeserializer` |
| `spring.json.trusted.packages` (`JsonDeserializer.TRUSTED_PACKAGES`) | `*` |
| `spring.json.use.type.headers` (`USE_TYPE_INFO_HEADERS`) | `false` |
| `spring.json.value.default.type` (`VALUE_DEFAULT_TYPE`) | `PaymentCompletedEvent` or `PaymentFailedEvent` per factory |
| Ack mode | `ContainerProperties.AckMode.MANUAL` |
| Error handler | `DefaultErrorHandler` with a logging recoverer (no DLT) |

Beans: `paymentCompletedConsumerFactory`, `paymentCompletedListenerContainerFactory`, `paymentFailedConsumerFactory`, `paymentFailedListenerContainerFactory`. The producer properties in `application.yml` (and the `type.mapping`) are unused by main code. `@EnableKafka` is on `NotificationServiceApplication`.

### 5.4 Resilience, security, caching, custom properties
None. There are no Resilience4j settings, no security, no cache, and no `@ConfigurationProperties`.

### 5.5 Test configuration
`application-test.yml` only sets `spring.kafka.consumer.bootstrap-servers: ${spring.embedded.kafka.brokers}` and `auto-offset-reset: earliest`. No test class in this module activates the `test` profile. Tests configure containers through `@DynamicPropertySource`.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **Idempotent consumer** | `service.NotificationService` (`existsByEventId` check), `notification_log.event_id UNIQUE`, `NotificationLogRepository` | Duplicate events are skipped. The unique constraint backs it up. |
| **Strategy / Port-Adapter** | `service.NotificationSender` (port), `service.MockNotificationSender` (adapter) | The sender can be replaced with real email or SMS. Used by `PaymentCompletedConsumer` only; `NotificationService` has its own private `sendNotification`. |
| **Manual offset acknowledgment** | `kafka.PaymentEventConsumer` (`Acknowledgment.acknowledge()` after success), `KafkaConsumerConfig` (`AckMode.MANUAL`, `enable.auto.commit=false`) | At-least-once consumption. |
| **Per-topic container factory** | `kafka.KafkaConsumerConfig` | One `ConsumerFactory` and `ConcurrentKafkaListenerContainerFactory` per event type, each with its own default type. |
| **Poison-message protection** | `ErrorHandlingDeserializer`, `DefaultErrorHandler` in `KafkaConsumerConfig` | Bad payloads are logged and skipped instead of blocking the partition. There is no DLT. |
| **Audit log / status tracking** | `entity.NotificationLog`, `NotificationStatus` (`PENDING`, `SENT`, `FAILED`) | Every event is recorded with its outcome. |
| **Builder** | `NotificationLog`, `PaymentCompletedEvent`, `PaymentFailedEvent` (Lombok `@Builder`) | |
| **DTO** | `dto.PaymentCompletedEvent`, `dto.PaymentFailedEvent` | Inbound event contracts. |
| **Repository** | `repository.NotificationLogRepository` | Spring Data JPA. |
| **JPA lifecycle callbacks** | `NotificationLog.onCreate` (`@PrePersist`), `onUpdate` (`@PreUpdate`) | Manages timestamps and a default `retryCount`. |
| **Constructor injection** | `NotificationService`, `PaymentEventConsumer`, `PaymentCompletedConsumer` | |

Patterns **not** present: Saga, Transactional Outbox, Circuit Breaker / Retry (despite the `retry_count` column), Specification, Event Sourcing, CQRS, Factory (beyond Lombok builders).

### Observations from reading the code
I found these by reading the source. I did not run the service or tests, and I changed no code.

1. **Two consumers on `payment.completed`.** `PaymentCompletedConsumer` (group `notification-sender`) duplicates `PaymentEventConsumer.consumePaymentCompleted` (group `notification-service`). Its handler takes no `Acknowledgment` while the factory uses manual ack mode, so its offsets are probably never committed and the group re-reads from its last committed position after each restart. It only logs, so the effect is repeated log lines, but it looks like leftover code.
2. **Two different "send" paths.** `NotificationService` has its own private `sendNotification` (logs plus `Thread.sleep(100)`), and the `NotificationSender` interface is used only by the second consumer.
3. **Failures are swallowed.** In `handlePaymentCompleted` and `handlePaymentFailed`, a `catch (Exception)` saves a `FAILED` row and returns normally. The listener then acknowledges the message, so a failed notification is **never retried**, and `retry_count` is never incremented. Because the `FAILED` row reuses the same `event_id`, a redelivery of that event is skipped as a duplicate.
4. **Possible rollback conflict.** The catch block sits inside the `@Transactional` method. If a repository call fails, the transaction can already be marked rollback-only, so the `FAILED` row may not be saved, and the method may throw at commit. The unit tests mock the repository, so they don't show the real behavior.
5. **No dead-letter topic** even though comments mention one. After the error handler gives up, the record is only logged.
6. **No notification for the payee** and no real recipient lookup; the recipient is `<payerAccountId>@example.com`.
7. **Hard-coded configuration.** Database URL and credentials (`postgres` / `postgres`) and the Kafka address have no environment-variable placeholders, unlike payment-service and account-service. A container deployment must override them with Spring's relaxed environment variables.
8. **`show-sql: true`** prints every SQL statement.
9. **Unused configuration.** The producer properties and `spring.json.type.mapping` in `application.yml`, and the redundant `idx_notification_log_event_id` index.
10. **Gateway route without a backend.** `/api/v1/notifications/**` is routed by the gateway to this service, which has no controller.
11. **Test layout.** `NotificationServiceApplicationTests` does not match Surefire's `**/*Test.java` include (its name ends in `Tests`), so Maven does not run it by default. The `*IntegrationTest` and `*AcceptanceTest` classes run only under Failsafe or the `all-tests` profile. `NotificationServiceApplicationTests` also starts the full context without a Kafka broker.
12. **Coverage gate.** The JaCoCo `check` goal (90% line, 85% branch) can fail the build when only the default unit tests have run.
13. **`PaymentEventConsumerIntegrationTest` / `PaymentNotificationAcceptanceTest`** inject `KafkaTemplate`s from `TestKafkaConfig` that serialize events with the Spring `JsonSerializer` and no type headers. This matches the "raw JSON" format that payment-service produces.

---

## Tests (`src/test/java/com/payments/platform/notificationservice`)

| Class | Type | Covers |
|---|---|---|
| `entity.NotificationLogTest` | unit | `@PrePersist` / `@PreUpdate` callbacks, builder defaults, setters |
| `service.NotificationServiceTest` | unit (Mockito) | Save flow for completed and failed events (two saves: `PENDING` then `SENT`), dedupe skip, failure path saving a `FAILED` row, message and subject formats, retry count 0, large amounts, long reasons, JPY |
| `kafka.PaymentEventConsumerTest` | unit (Mockito) | Both listeners acknowledge on success and do not acknowledge when the service throws |
| `unit.consumers.PaymentCompletedConsumerTest` | unit (Mockito) | `PaymentCompletedConsumer` calls `NotificationSender` |
| `repository.NotificationLogRepositoryIntegrationTest` | `@DataJpaTest` + Testcontainers PostgreSQL | CRUD, unique `event_id`, null handling, long messages, retry count update |
| `kafka.PaymentEventConsumerIntegrationTest` | `@SpringBootTest` + Testcontainers Kafka and PostgreSQL | End-to-end consumption, dedupe, ordering of several events, mixed events, notification details |
| `integration.consumers.PaymentCompletedConsumerIntegrationTest` | `@SpringBootTest` + Testcontainers | Event reaches a `@MockBean NotificationSender` |
| `acceptance.PaymentNotificationAcceptanceTest` | `@SpringBootTest` + Testcontainers | Completed and failed flows, duplicates, many events, large amounts, long reasons, timestamps |
| `NotificationServiceApplicationTests` | `@SpringBootTest` + Testcontainers PostgreSQL | Context loads |
| `config.TestKafkaConfig` | test helper | `KafkaTemplate` beans `kafkaTemplateCompleted` and `kafkaTemplateFailed` |

Not covered: the exception-rollback behavior of `NotificationService` against a real database, `KafkaConsumerConfig.errorHandler()` and poison-message handling.
