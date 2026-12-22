# fraud-service

Technical documentation generated from the source in `fraud-service/`: `pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, all classes under `src/main/java` and all tests plus `application-test.yml` under `src/test`. The parent `pom.xml` was read for inherited dependencies.

Base package: `com.payments.platform.fraudservice`. Stack: Spring Boot 3.3.0, Java 21, servlet (Spring MVC) stack, port `8082`.

The module is small: one controller, one service, one properties record, three DTO/config classes and an application class (7 main source files). It is stateless.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
fraud-service evaluates the risk of a payment before money moves. Given payer, amount and currency, it returns a numeric risk score, an `APPROVE` or `REJECT` decision, and a list of reasons. The current rule set has one rule: amounts above a configured high-value threshold are rejected.

### Bounded context
Risk assessment only. It does not store anything, does not know about accounts or ledgers, and does not publish or consume events. payment-service calls it synchronously as step 1 of the payment saga.

### Key dependencies

Declared in `fraud-service/pom.xml`: only `io.micrometer:micrometer-tracing-bridge-otel` (trace and span ids in logs), plus the `spring-boot-maven-plugin`.

Inherited from the parent `pom.xml`: `spring-boot-starter-web`, `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder`, `micrometer-registry-prometheus`, `lombok` (optional), `spring-boot-starter-test`.

Not present: JPA, JDBC driver, Flyway, Kafka, OpenFeign, Resilience4j, Spring Security, Redis. The README's description of a `fraud_db` database with `risk_rules` and `risk_history` tables does not match this code (see section 4).

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls

| Caller | Call |
|---|---|
| payment-service (`client.FraudClient`) | `POST /api/v1/risk/evaluate`, base URL from `external-services.fraud-service-url` (default `http://localhost:8082`) |
| api-gateway-service | Routes `/api/v1/risk/**` to `FRAUD_SERVICE_URL` (default `http://localhost:8082`), JWT required at the gateway |
| External clients / curl directly | `POST /api/v1/risk/evaluate` (no auth enforced here) |
| Monitoring / Kubernetes | Actuator endpoints |

### Outbound calls
None. No `RestTemplate`, `WebClient` or `OpenFeign`, so there are no outbound URLs, timeouts or fallbacks.

The fallback that matters is on the caller side: `FraudClient.evaluateRiskFallback` in payment-service returns `APPROVE` (risk score 0) if this service is unreachable or its circuit is open.

### Kafka event flows
- **Consumed topics:** none.
- **Produced topics:** none.

The module has no Kafka dependency or properties. (`src/test/resources/application-test.yml` contains a `spring.kafka` block with `group-id: fraud-test-group`, but nothing in the module uses it.)

---

## 3. Offered APIs (REST / Gateway Endpoints)

One `@RestController`: `api.FraudController`, `@RequestMapping("/api/v1/risk")`. There is no `@RestControllerAdvice`, so Spring's default error handling applies.

### 3.1 `POST /api/v1/risk/evaluate`

| Item | Detail |
|---|---|
| Method / path | `POST /api/v1/risk/evaluate` |
| Headers | `Content-Type: application/json`. No custom headers. |
| Path / query params | none |
| Body | `FraudCheckRequest` (`@Valid @RequestBody`) |
| Response | `200 OK` with `FraudCheckResponse` |
| Errors | `400 Bad Request` for validation failures or malformed JSON (Spring defaults). `server.error.include-message=always` and `include-binding-errors=always` add the message and field errors to the default error body. 500 for unexpected errors. |
| Auth | None in this service. The API gateway requires a JWT for `/api/v1/risk/**`. |

`FraudCheckRequest` (`@Data`):

| Field | Type | Validation |
|---|---|---|
| `payerAccountId` | `UUID` | `@NotNull` ("Payer account ID cannot be null") |
| `amount` | `BigDecimal` | `@NotNull` ("Amount cannot be null"), `@Positive` ("Amount must be greater than 0") |
| `currency` | `String` | `@NotBlank` ("Currency cannot be blank"), `@Pattern("^[A-Z]{3}$")` (message "Currency must be a valid ISO 4217 code (3 uppercase letters, e.g., USD, INR, EUR)") |

`FraudCheckResponse` (`@Data @Builder`):

| Field | Type | Notes |
|---|---|---|
| `riskScore` | `int` | `10` or `90` with the current rule |
| `decision` | `String` | `"APPROVE"` or `"REJECT"` |
| `reasons` | `List<String>` | Empty when approved |

Examples:

```
POST /api/v1/risk/evaluate {"payerAccountId":"1111…","amount":100.00,"currency":"INR"}
200 {"riskScore":10,"decision":"APPROVE","reasons":[]}

POST … {"payerAccountId":"1111…","amount":20000.00,"currency":"USD"}
200 {"riskScore":90,"decision":"REJECT","reasons":["Transaction amount exceeds high-value threshold: 10000.00"]}
```

The README's example shows `riskScore: 25` and a reason text "Amount exceeds maximum transaction limit of 10000". Both differ from what the code produces.

The contract with payment-service: payment-service's `FraudCheckRequest` sends `payerAccountId` as a `String`, which this service parses into a `UUID`. A non-UUID account id would get 400. payment-service's `FraudCheckResponse` record (`riskScore`, `decision`, `reasons`) matches these field names exactly, which matters because its Feign `ObjectMapper` fails on unknown properties.

### 3.2 Actuator
`management.endpoints.web.exposure.include = health,info,metrics,prometheus,loggers`. `/actuator/health` shows details and has liveness and readiness probes. All are unauthenticated, including `/actuator/loggers`.

### 3.3 Security
None. No Spring Security dependency. Anyone who can reach port 8082 can call the endpoint.

---

## 4. Database Schema & Table Responsibilities

**The module owns no database tables.**

- No `@Entity` classes.
- No `src/main/resources/db/migration` or `schema.sql`.
- No JPA, JDBC or Flyway dependency, no datasource properties in `application.yml`.
- No `@Transactional` and no locking.

Consequences:
- The README architecture diagram shows a `fraud_db` with `risk_rules` and `risk_history`, and the README tells you to create `fraud_db`. This service never connects to it. The database is not needed to run fraud-service.
- There is no history, so velocity checks and account-age rules (listed in the README roadmap) have nowhere to read from yet.
- `src/test/resources/application-test.yml` defines a datasource (`jdbc:postgresql://localhost:5432/frauddb`, `testuser`/`testpass`), `jpa.hibernate.ddl-auto: create-drop` and `flyway.enabled: false`. These are unused because no JPA or Flyway libraries are on the classpath, and none of the tests activate the `test` profile.

---

## 5. Configuration Details (`application.yml` & Environment)

One file: `src/main/resources/application.yml`.

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `spring.application.name` | `fraud-service` |
| `server.port` | `8082` |
| `server.error.include-message` | `always` |
| `server.error.include-binding-errors` | `always` |
| Active profile / virtual threads | none set |
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus,loggers` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled`, `readinessState.enabled` | `true`, `true` |
| `management.metrics.tags.application` | `${spring.application.name}` |
| `management.tracing.sampling.probability` | `1.0` |
| `logging.level.root` | `INFO` |
| `logging.level.com.payments.platform` | `DEBUG` |

`logback-spring.xml`: JSON console logging with `LogstashEncoder`, MDC keys `traceId`, `spanId`, `correlationId`, `idempotencyKey`, a `service` field, root level `INFO` and `com.payments.platform` at `DEBUG`. Nothing in this module sets `correlationId` or `idempotencyKey`.

### 5.2 PostgreSQL / JPA / HikariCP / Flyway
Not configured (no database).

### 5.3 Kafka
Not configured. No producer or consumer properties, no `spring.json.trusted.packages`, no DLQ.

### 5.4 Resilience, security, caching
None configured.

### 5.5 Custom `@ConfigurationProperties`

`config.FraudDetectionProperties` (record, `@ConfigurationProperties(prefix = "fraud.detection")`, `@Validated`), registered by `@EnableConfigurationProperties(FraudDetectionProperties.class)` on `FraudServiceApplication`.

| Property key | Record component | Type | Validation | Value in `application.yml` |
|---|---|---|---|---|
| `fraud.detection.risk-score-threshold` | `riskScoreThreshold` | `Integer` | `@NotNull`, `@Min(0)`, `@Max(100)` | `75` |
| `fraud.detection.high-value-threshold` | `highValueThreshold` | `BigDecimal` | `@NotNull`, `@Min(0)` | `10000.00` |

If either value is missing or out of range, the service fails at startup. There are no environment-variable placeholders; override with `FRAUD_DETECTION_RISKSCORETHRESHOLD` / `FRAUD_DETECTION_HIGHVALUETHRESHOLD` through Spring's relaxed binding, or `--fraud.detection.*` arguments.

### 5.6 Test configuration
`src/test/resources/application-test.yml`: datasource, JPA, Flyway and Kafka settings that nothing in the module uses (see sections 2 and 4), plus `logging.level.root: WARN`, `logging.level.com.payments.platform: DEBUG` and `server.port: 0`.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **Layered architecture (controller, service)** | `api.FraudController` to `detection.FraudDetectionService` | Thin controller that delegates all logic. |
| **Externalized, validated configuration** | `config.FraudDetectionProperties` (`@ConfigurationProperties` + `@Validated` record) | Thresholds are not hard-coded; invalid values fail fast at startup. |
| **Builder** | `api.FraudCheckResponse` (`@Builder`) | Used in `FraudDetectionService.evaluate`. |
| **DTO** | `api.FraudCheckRequest`, `api.FraudCheckResponse` | Separate request and response objects; no entity layer. |
| **Rule-based scoring (single hard-coded rule)** | `detection.FraudDetectionService.evaluate` | Base score `10`; `+80` if `amount > highValueThreshold`; decision is `REJECT` when `score >= riskScoreThreshold`. It is a plain `if` and is not a pluggable Strategy or rule engine. |
| **Constructor injection** | `FraudDetectionService`; `FraudController` via `@RequiredArgsConstructor` | |
| **Stateless service** | whole module | No state, so it scales horizontally without coordination. |

Patterns **not** present: Saga, Transactional Outbox, Idempotency key handling (the evaluation is a pure function, so it is naturally idempotent), Circuit Breaker / Retry (these live in payment-service's `FraudClient`), Strategy, Factory, Specification, Event Sourcing, CQRS.

### Observations from reading the code
I found these by reading the source. I did not run the service or tests, and I changed no code.

1. **The scoring has only two outcomes.** The score is always `10` (approve) or `90` (reject). `riskScoreThreshold` (75) therefore has no effect between those values; any threshold between 11 and 90 behaves the same.
2. **The comparison is strict.** An amount exactly equal to the high-value threshold (`10000.00`) is approved; `10000.01` is rejected.
3. **Currency is ignored.** The same `10000.00` limit applies to USD, INR, JPY and every other currency, so 10,000 INR is treated like 10,000 USD. `payerAccountId` is also not used by any rule.
4. **README mismatches.** The README describes a `fraud_db`, `risk_rules` and `risk_history` tables, an example `riskScore` of 25, and a different reason text. None of these exist in the code.
5. **Reason text embeds the configured threshold** (`"Transaction amount exceeds high-value threshold: 10000.00"`), so changing the config changes the message.
6. **Default error responses.** With no `@RestControllerAdvice`, invalid input returns Spring's default error JSON, which is not the same shape as account-service's custom error body.
7. **No auth, and `/actuator/loggers` is exposed**, so log levels can be changed by anyone who can reach the port.
8. **Unused test config.** `application-test.yml` configures a database and Kafka that the module does not use, and no test activates the `test` profile.

---

## Tests (`src/test/java/com/payments/platform/fraudservice`)

| Class | Type | Covers |
|---|---|---|
| `unit.api.FraudCheckRequestValidationTest` | unit (Bean Validation) | Valid request; null `payerAccountId`; null, zero and negative `amount`; blank `currency` (2 violations: `@NotBlank` and `@Pattern`); null `currency`; 4-letter and lowercase `currency`; nine valid currency codes |
| `integration.FraudDetectionServiceApplicationTests` | `@SpringBootTest` | `contextLoads` (no containers needed) |
| `acceptance.FraudRiskEvaluationAcceptanceTest` | `@SpringBootTest` (random port) + `TestRestTemplate` | `100.00 USD` returns 200 with `APPROVE`; `20000.00 USD` returns 200 with `REJECT` |

Not covered: `FraudDetectionService` unit tests (boundary at exactly `10000.00`, custom thresholds), `FraudDetectionProperties` validation failures, and the response `riskScore` / `reasons` fields.
