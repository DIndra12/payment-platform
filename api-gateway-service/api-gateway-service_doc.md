# api-gateway-service

Technical documentation generated from the source in `api-gateway-service/` (`pom.xml`, `src/main/resources/application.yml`, `logback-spring.xml`, `Dockerfile`, all classes under `src/main/java` and `src/test/java`).

Facts used throughout: Spring Boot 3.3.0 (parent `spring-boot-starter-parent`), Spring Cloud 2023.0.2, Java 21, reactive stack (WebFlux / Netty). Base package `com.payments.platform.apigateway`.

---

## 1. Module Purpose & Core Responsibilities

### Purpose
`api-gateway-service` is the single HTTP entry point for the payment platform. It is a stateless Spring Cloud Gateway application (`@SpringBootApplication` class `ApiGatewayApplication`, port `8080`). It does three things:

1. **Routing**: maps `/api/v1/<resource>/**` path prefixes to the five backend services (`GatewayConfig.routeLocator`).
2. **Authentication**: validates the `Authorization: Bearer <JWT>` header (`JwtAuthenticationFilter` + `KeycloakTokenValidator`) and forwards the caller identity as `X-User-Id` / `X-User-Roles`.
3. **Rate limiting**: per-user token bucket of 100 requests/minute (`RateLimitFilter`, Bucket4j).

### Bounded context
The gateway owns no business data. It has no database, no Kafka producers or consumers and no domain logic. Its context is edge security and traffic management. The root `pom.xml` lists it as the first `<module>`, next to `account-service`, `fraud-service`, `payment-service`, `notification-service` and `transaction-history-service`.

This closes the "API Gateway" item that `README.md` lists as a future Phase 2 task and that the transaction-history section refers to ("JWT validation at the API Gateway").

### Key dependencies (`pom.xml`)

| Dependency | Version | Role |
|---|---|---|
| `spring-cloud-starter-gateway` | managed by Spring Cloud 2023.0.2 | Routing, `AbstractGatewayFilterFactory` |
| `spring-boot-starter-webflux` | managed by Boot 3.3.0 | Reactive HTTP server (Netty) |
| `spring-boot-starter-security` | managed | WebFlux security chain (`SecurityConfig`) |
| `spring-boot-starter-oauth2-resource-server` | managed | Keycloak `issuer-uri` / `jwk-set-uri` properties. The auto-configured resource server is not what validates tokens (see section 6 notes). |
| `io.jsonwebtoken:jjwt-api` | 0.11.5 | JWT parsing (`Jwts`, `Claims`) |
| `io.jsonwebtoken:jjwt-impl`, `jjwt-jackson` | 0.11.5 (runtime) | JJWT implementation and JSON |
| `com.github.vladimir-bukhtoyarov:bucket4j-core` | 7.6.0 | Token-bucket rate limiting |
| `spring-boot-starter-logging`, `lombok` (optional) | managed | Logging, `@Slf4j`, `@RequiredArgsConstructor` |
| `spring-boot-starter-actuator` | managed | `/actuator/**` |
| `io.micrometer:micrometer-tracing-bridge-otel` | managed | Tracing bridge to OpenTelemetry |
| `spring-boot-starter-test`, `spring-security-test`, `reactor-test` | test scope | Tests |

Build plugins: `spring-boot-maven-plugin` (excludes Lombok from the jar) and `jacoco-maven-plugin` 0.8.10 (`prepare-agent`, `report` in the `test` phase).

Not present in this module: Kafka, JPA, JDBC, Flyway, Liquibase, Redis, OpenFeign, Resilience4j. The parent `pom.xml` adds these dependencies to every module, including this one: `spring-boot-starter-web`, `spring-boot-starter-actuator`, `spring-boot-starter-validation`, `logstash-logback-encoder` (used by `logback-spring.xml`), `micrometer-registry-prometheus`, lombok and `spring-boot-starter-test`. The inherited servlet `spring-boot-starter-web` sits next to WebFlux in this reactive gateway, which is why `spring.main.web-application-type: reactive` is set explicitly.

---

## 2. Inter-Service Interactions (Sync & Async)

### Inbound calls
| Caller | How |
|---|---|
| External clients (browser, curl, mobile, other systems) | HTTP to `:8080` with `Authorization: Bearer <JWT>` |
| Docker `HEALTHCHECK` (in `Dockerfile`) | `wget http://localhost:8080/actuator/health`, interval 30s, timeout 3s, start-period 10s, retries 3 |
| Kubernetes / monitoring | `/actuator/health` (liveness and readiness probes enabled), `/actuator/prometheus` |

No backend service calls the gateway.

### Outbound calls (synchronous, reverse proxy)
Outbound calls are made by Spring Cloud Gateway's `NettyRoutingFilter`. There is no `RestTemplate`, `WebClient` or `OpenFeign` code. The only outbound HTTP made by hand is the JWKS download in `KeycloakTokenValidator`.

| Route id | Path predicate | Target URI (property → default) | Filters |
|---|---|---|---|
| `account-service` | `/api/v1/accounts/**` | `services.account.url` → `ACCOUNT_SERVICE_URL` → `http://localhost:8081` | `JwtAuthenticationFilter`, `RateLimitFilter` |
| `payment-service` | `/api/v1/payments/**` | `services.payment.url` → `PAYMENT_SERVICE_URL` → `http://localhost:8083` | same |
| `fraud-service` | `/api/v1/risk/**` | `services.fraud.url` → `FRAUD_SERVICE_URL` → `http://localhost:8082` | same |
| `notification-service` | `/api/v1/notifications/**` | `services.notification.url` → `NOTIFICATION_SERVICE_URL` → `http://localhost:8084` | same |
| `transaction-history-service` | `/api/v1/transactions/**` | `services.transaction-history.url` → `TRANSACTION_HISTORY_SERVICE_URL` → `http://localhost:8085` | same |
| `health-check` | `/actuator/**` | hard-coded `http://api-gateway-service:8080` | none |

Other outbound call:

| Target | Where | Details |
|---|---|---|
| Keycloak JWKS endpoint | `KeycloakTokenValidator.getPublicKey` | `new URL(jwkSetUri).openStream()`. The default is `http://localhost:8090/realms/payment-platform/protocol/openid-connect/certs`. The call is blocking, has no explicit timeout, and the result is cached in memory for 1 hour (`CACHE_DURATION = 3600000`). |

**Timeouts and fallbacks.** None are configured.
- No `spring.cloud.gateway.httpclient.*` (connect or response timeout) properties exist, so Spring Cloud Gateway defaults apply.
- There is no circuit breaker, retry filter or fallback route.
- If a backend is down, the proxy returns the gateway's default error response. The tests assume 404 for this case (e.g. `acceptanceTest_UserCanAuthenticateAndAccessAPI`). I did not run the tests to confirm.
- The `health-check` route points at `http://api-gateway-service:8080`, which resolves only when the gateway runs in a container with that hostname. Locally, `/actuator/**` is served by the gateway's own actuator endpoints through Spring Boot. See the note in section 6.

### Kafka event flows
**Not applicable.** The module has no Kafka dependency, no `@KafkaListener`, no `KafkaTemplate` and no Kafka properties.

- *Consumed topics*: none.
- *Produced topics*: none.

(Topics such as `payment.completed`, `payment.failed`, `account.debited` and `account.credited` belong to the other services.)

---

## 3. Offered APIs (REST / Gateway Endpoints)

The module has no `@RestController`. All endpoints are gateway routes defined in `GatewayConfig.routeLocator`, plus Actuator endpoints. HTTP methods are not restricted at the gateway (routes use only `.path(...)`), so any method is proxied. Request and response bodies are passed through unchanged, so the DTO fields and validation rules are those of the target service. See the README for the downstream contracts.

### 3.1 Gateway routes

| Gateway path | Methods | Proxied to | Auth |
|---|---|---|---|
| `/api/v1/accounts/**` | all | account-service (`:8081`) | JWT required, except account creation (see below) |
| `/api/v1/payments/**` | all | payment-service (`:8083`) | JWT required |
| `/api/v1/risk/**` | all | fraud-service (`:8082`) | JWT required |
| `/api/v1/notifications/**` | all | notification-service (`:8084`) | JWT required |
| `/api/v1/transactions/**` | all | transaction-history-service (`:8085`) | JWT required |
| `/actuator/**` | all | `http://api-gateway-service:8080` (route) | none |

Common request details:

| Item | Detail |
|---|---|
| Required header | `Authorization: Bearer <token>` (case-sensitive `Bearer `, one space) |
| Headers passed through | all client headers, including `Idempotency-Key` and `Content-Type` |
| Headers the filter attempts to add | `X-User-Id` (JWT `sub`), `X-User-Roles` (comma-joined `roles` claim). See the note on `mutate()` in section 6. |
| Path and query params, body | unchanged, validated by the target service |

Examples that match README endpoints:
- `POST /api/v1/payments` (header `Idempotency-Key`; body `payerAccountId`, `payeeAccountId`, `amount`, `currency`)
- `GET /api/v1/accounts/{accountId}/balance` and `/ledger`
- `POST /api/v1/risk/evaluate`
- `GET /api/v1/transactions/account/{accountId}`, `/summary`, and `/api/v1/transactions/{paymentId}`

### 3.2 Status codes produced by the gateway itself

| Code | Condition | Source |
|---|---|---|
| 401 Unauthorized | `Authorization` header missing or blank | `JwtAuthenticationFilter` |
| 401 | Header does not start with `Bearer ` (Basic, lowercase `bearer`, raw token) | `JwtAuthenticationFilter` |
| 401 | Token invalid, expired, malformed or unsupported (`JwtValidationException`) | `JwtAuthenticationFilter`, `KeycloakTokenValidator` |
| 429 Too Many Requests | More than 100 requests per minute for the same `X-User-Id`. Response header `Retry-After: 60`. | `RateLimitFilter` |
| 500 Internal Server Error | Any other exception inside the JWT filter | `JwtAuthenticationFilter` |
| Other codes | Whatever the backend returns (200, 202, 400, 404 etc.) is passed through | Gateway proxy |

All gateway-generated errors have an empty body (`setComplete()`).

### 3.3 Security and auth rules per route

| Rule | Detail |
|---|---|
| Spring Security chain (`SecurityConfig`) | `@EnableWebFluxSecurity`. CSRF, HTTP Basic and form login are disabled. `authorizeExchange(... anyExchange().permitAll())`. Authentication is not enforced here. |
| Per-route authentication | `JwtAuthenticationFilter` (first filter on the five `/api/v1/**` routes) |
| **Exemption** | `POST` where the path matches `^/api/v1/accounts/[a-f0-9\-]+/?$` skips JWT, and so skips rate limiting too, because no `X-User-Id` is set. The code comment says this is for end-to-end test setup. It is currently active in all profiles. |
| Authorization (role checks) | None. `X-User-Roles` is forwarded but no route checks it. |
| Ownership check (token `sub` vs `accountId`) | Not implemented. The README warning about transaction-history still applies in practice. |
| `/actuator/**` | No JWT, no rate limit. `management.endpoints.web.exposure.include` is `health,info,metrics,prometheus`. |

### 3.4 Actuator endpoints (served by the gateway)

| Path | Notes |
|---|---|
| `/actuator/health` | `show-details: always`, liveness and readiness probes enabled |
| `/actuator/health/liveness`, `/actuator/health/readiness` | via `management.endpoint.health.probes.enabled: true` |
| `/actuator/info` | |
| `/actuator/metrics` | |
| `/actuator/prometheus` | `micrometer-registry-prometheus` is inherited from the parent POM |

---

## 4. Database Schema & Table Responsibilities

**The module owns no database tables.**

- No `@Entity` classes exist.
- No `src/main/resources/db/migration`, `schema.sql` or Liquibase changelog exists.
- `application.yml` excludes these auto-configurations:
  - `org.springframework.boot.autoconfigure.jdbc.DataSourceAutoConfiguration`
  - `org.springframework.boot.autoconfigure.orm.jpa.HibernateJpaAutoConfiguration`
  - `org.springframework.boot.autoconfigure.data.redis.RedisAutoConfiguration`
- No JPA relationships, `@Transactional` boundaries, `@Version` or pessimistic locks exist.

The only state is in memory:

| State | Class | Structure | Consequence |
|---|---|---|---|
| Rate-limit buckets | `RateLimitFilter.buckets` | `ConcurrentHashMap<String, Bucket>` keyed by user id, never evicted | Counters reset on restart and are not shared between gateway instances. Memory grows with the number of distinct users. |
| Keycloak public keys | `KeycloakTokenValidator.cachedKeys` / `keysCacheTime` | `Map<String, PublicKey>` (a plain `HashMap`), 1-hour TTL | Not thread-safe. A new `kid` is fetched only after the cache has expired or when the `kid` is missing from the cache. |

(Database names `payment_db`, `account_db` etc. in the README belong to the other services.)

---

## 5. Configuration Details (`application.yml` & Environment)

Only one file exists: `src/main/resources/application.yml`. There are no profile-specific files, although `spring.profiles.active` is `local`. `logback-spring.xml` configures logging.

### 5.1 Server & Spring Boot

| Property | Value |
|---|---|
| `server.port` | `8080` |
| `server.servlet.context-path` | `/` |
| `spring.application.name` | `api-gateway-service` |
| `spring.profiles.active` | `local` |
| `spring.main.web-application-type` | `reactive` |
| `spring.autoconfigure.exclude` | `DataSourceAutoConfiguration`, `HibernateJpaAutoConfiguration`, `RedisAutoConfiguration` |
| Virtual threads (`spring.threads.virtual.enabled`) | not set |

### 5.2 Actuator / observability

| Property | Value |
|---|---|
| `management.endpoints.web.exposure.include` | `health,info,metrics,prometheus` |
| `management.endpoint.health.show-details` | `always` |
| `management.endpoint.health.probes.enabled` | `true` |
| `management.health.livenessState.enabled` | `true` |
| `management.health.readinessState.enabled` | `true` |
| `management.metrics.export.prometheus.enabled` | `true` |
| `management.tracing.sampling.probability` | `1.0` |

`logback-spring.xml`: a `CONSOLE` appender with `LogstashEncoder` (JSON). It includes the MDC keys `traceId`, `spanId`, `correlationId` and `idempotencyKey`, plus the custom field `{"service":"${appName}"}`. Root level is `INFO` and `com.payments.platform` is `DEBUG`.

Logging levels in `application.yml`: `root: INFO`, `com.payments.platform: DEBUG`, `org.springframework.cloud.gateway: DEBUG`, `io.jsonwebtoken: DEBUG`.

### 5.3 PostgreSQL / JPA / HikariCP / Flyway / Liquibase
Not configured. The module has no datasource (auto-configuration excluded).

### 5.4 Kafka producer & consumer
Not configured. No `spring.kafka.*` properties, serializers, `spring.json.trusted.packages` or DLQ handlers exist.

### 5.5 Security (Keycloak and local JWT)

| Property | Environment variable | Default |
|---|---|---|
| `spring.security.oauth2.resourceserver.jwt.issuer-uri` | `KEYCLOAK_ISSUER_URI` | `http://localhost:8090/realms/payment-platform` |
| `spring.security.oauth2.resourceserver.jwt.jwk-set-uri` | `KEYCLOAK_JWK_SET_URI` | `http://localhost:8090/realms/payment-platform/protocol/openid-connect/certs` |
| `jwt.secret` | none | `your-super-secret-key-that-is-at-least-32-characters-long-for-hs256` (HS256 key, committed in the file) |
| `jwt.expiration` | none | `3600000` (ms, 1 hour; used by `JwtUtil.generateToken`) |

`@Value` defaults in code, used if the property is missing:
- `KeycloakTokenValidator`: `issuerUri`, `jwkSetUri` and `fallbackSecret` (default `jwt.secret` as above).
- `JwtUtil`: `jwt.secret` default `your-secret-key-min-32-chars-for-production`, `jwt.expiration` default `3600000`.

### 5.6 Backend service URLs

| Property | Environment variable | Default |
|---|---|---|
| `services.account.url` | `ACCOUNT_SERVICE_URL` | `http://localhost:8081` |
| `services.payment.url` | `PAYMENT_SERVICE_URL` | `http://localhost:8083` |
| `services.fraud.url` | `FRAUD_SERVICE_URL` | `http://localhost:8082` |
| `services.notification.url` | `NOTIFICATION_SERVICE_URL` | `http://localhost:8084` |
| `services.transaction-history.url` | `TRANSACTION_HISTORY_SERVICE_URL` | `http://localhost:8085` |

The YAML comment says to set these to Docker hostnames when the gateway runs in a container.

### 5.7 Resilience, caching, custom properties

| Area | Status |
|---|---|
| Resilience4j / retry / circuit breaker / timeouts | Not configured |
| Spring Cache / Redis | Not used (Redis auto-configuration excluded) |
| `@ConfigurationProperties` | None. `@Value` is used instead (`GatewayConfig`, `JwtUtil`, `KeycloakTokenValidator`). |
| Hard-coded constants | `RateLimitFilter.REQUESTS_PER_MINUTE = 100`, `KeycloakTokenValidator.CACHE_DURATION = 3600000`, `Retry-After: 60` |

### 5.8 Container (`Dockerfile`)
Multi-stage build. The builder stage is `eclipse-temurin:21-jdk-alpine` and runs `./mvnw dependency:go-offline -B`, then `./mvnw clean package -DskipTests -q`. The runtime stage is `eclipse-temurin:21-jre-alpine` and runs as non-root user `gateway` (uid 1000). It does `EXPOSE 8080` and `ENTRYPOINT ["java","-jar","app.jar"]`. The build copies only `.mvn`, `mvnw`, `pom.xml` and `src`. Since `pom.xml` has a `<parent>` with `relativePath ../pom.xml`, building with the module directory as the Docker context may fail to resolve the parent. I did not test this.

---

## 6. Design Patterns & Architectural Practices Implemented

| Pattern | Where | How |
|---|---|---|
| **API Gateway / Reverse Proxy** | `config.GatewayConfig.routeLocator` | Path-based routes for five backend services. |
| **Chain of Responsibility (filter chain)** | `JwtAuthenticationFilter` then `RateLimitFilter` per route | The order matters because the rate limiter keys on the `X-User-Id` header that the JWT filter sets (see the caveat below). |
| **Factory** | `JwtAuthenticationFilter`, `RateLimitFilter` (both extend `AbstractGatewayFilterFactory<Config>`) | `apply(Config)` builds a `GatewayFilter`. The static nested `Config` classes are empty. |
| **Token Bucket rate limiting** | `filter.RateLimitFilter` | Bucket4j `Bandwidth.classic(100, Refill.intervally(100, 1 min))`, one `Bucket` per user (`computeIfAbsent`). Fails open on errors. |
| **Strategy / Fallback chain (token validation)** | `util.KeycloakTokenValidator.validateToken` | Strategy 1: `validateWithKeycloak` (RSA public key from JWKS, `kid` lookup via `SigningKeyResolverAdapter`, `requireIssuer(issuerUri)`). Strategy 2: `validateWithLocalSecret` (HS256 with `jwt.secret`). Both are tried in sequence. These are private methods, not a pluggable interface. |
| **Cache-aside (key cache)** | `KeycloakTokenValidator.getPublicKey` | In-memory JWKS key cache, 1-hour TTL. |
| **Exception translation** | `exception.JwtValidationException` | Library exceptions (`ExpiredJwtException`, `SignatureException`, `MalformedJwtException`, `UnsupportedJwtException`) become one domain exception, which the filter maps to 401. |
| **Utility / Helper** | `util.JwtUtil` | Parse/validate and generate HS256 tokens. It is not used by the main filter path (the filter uses `KeycloakTokenValidator`). Used only in `JwtUtilTest`. |
| **Stateless security** | `config.SecurityConfig` | CSRF, Basic and form login disabled; everything `permitAll`. Auth happens in the route filters. |
| **Builder** | `RouteLocatorBuilder`, `Jwts.builder()` / `Jwts.parserBuilder()`, `Bucket4j.builder()` | Library fluent builders. |
| **Externalized configuration** | `application.yml` `${ENV:default}` | Service URLs and Keycloak endpoints are environment-driven. |
| **Observability** | `logback-spring.xml`, Actuator, `micrometer-tracing-bridge-otel` | JSON logs with `traceId`/`spanId`, health probes, 100% trace sampling. |

Patterns **not** present: Saga, Transactional Outbox, Idempotency-key handling (the `Idempotency-Key` header is only passed through; the payment-service handles it), Circuit Breaker / Retry, Specification, Event Sourcing, CQRS, DTO/Mapper.

### Observations from reading the code
These are things I noticed while documenting. I did not change any code.

1. **Identity headers may not reach the backend.** In `JwtAuthenticationFilter`, `exchange.getRequest().mutate()...build()` creates a mutated request but the result is discarded. `chain.filter(exchange)` is called with the original exchange. If so, `X-User-Id` / `X-User-Roles` are not forwarded, and `RateLimitFilter` always sees a missing `X-User-Id`, skips limiting and logs "No user ID in request headers". The fix is `chain.filter(exchange.mutate().request(mutatedRequest).build())`. Also, a client can send its own `X-User-Id`, which is not stripped.
2. **Account-creation JWT bypass.** `POST /api/v1/accounts/<hex-id>` is unauthenticated in every profile. Consider gating it on the `local`/test profile.
3. **Hard-coded fallback secret.** The local HS256 fallback accepts any token signed with the secret committed in `application.yml`, so anyone who can read the repository can mint accepted tokens in production. Keycloak failure also silently falls through to this path.
4. **Tests use a different secret.** `TestTokenGenerator.SECRET` is `test-secret-key-that-is-long-enough-for-hs256`, but `KeycloakTokenValidator` falls back to `jwt.secret` from `application.yml` (`your-super-secret-key-…`). No test profile overrides it. Tokens from `TestTokenGenerator` would then be rejected, which would make tests that expect a non-401 fail. I did not run the tests to confirm.
5. **Blocking JWKS call.** `new URL(jwkSetUri).openStream()` is a blocking call without a timeout inside a reactive (Netty event-loop) filter.
6. **Non-thread-safe key cache.** `cachedKeys` is a plain `HashMap` that is mutated concurrently.
7. **Role claim.** Roles are read from the custom `roles` claim. Keycloak puts roles under `realm_access.roles`, so Keycloak tokens would typically produce an empty role list.
8. **Unused dependencies/config.** `spring-boot-starter-oauth2-resource-server` is on the classpath, but `SecurityConfig` does not call `oauth2ResourceServer()`, so the `spring.security.oauth2.resourceserver.*` properties are only read through `@Value` in `KeycloakTokenValidator`.
9. **`health-check` route.** It proxies `/actuator/**` to `http://api-gateway-service:8080` (a container hostname), which would not resolve locally if the route takes priority over the actuator endpoint.
10. **Unbounded bucket map.** `RateLimitFilter.buckets` has no eviction.

---

## Tests (`src/test/java/com/payments/platform/apigateway`)

| Class | Type | Covers |
|---|---|---|
| `config.GatewayConfigTest` | `@SpringBootTest` (RANDOM_PORT) + `WebTestClient` | RouteLocator bean exists; `/actuator/health` is 2xx; all protected prefixes return 401 without a token; unknown path returns 404. |
| `filter.JwtAuthenticationFilterIntegrationTest` | `@SpringBootTest` | Valid token passes (expects 200), no token / invalid token / missing `Bearer ` prefix return 401, health needs no auth. |
| `filter.RateLimitFilterTest` | plain unit test | Bucket4j semantics (100 per minute, per-user separation, refill after 1 second). It builds its own buckets and does not drive `RateLimitFilter` itself, apart from checking that `apply()` returns a filter. |
| `GatewayIntegrationTest` | `@SpringBootTest` | Auth, routing and header scenarios; expects 404 when backends are down. |
| `GatewayAcceptanceTest` | `@SpringBootTest` | Auth flow, routing, rate limit (101st request returns 429 with `Retry-After`), invalid tokens, health, multi-user scenarios. |
| `util.JwtUtilTest` | plain unit test | Generate/validate, forged, malformed and empty tokens, role extraction. |
| `util.TestTokenGenerator` | test helper | HS256 tokens with secret `test-secret-key-that-is-long-enough-for-hs256`; supports expired tokens. |

Test expectations that depend on the environment (404 for a missing backend, 200 in `JwtAuthenticationFilterIntegrationTest`) are inconsistent with each other. The same call, a valid token to `GET /api/v1/accounts/123`, is expected to return 200 in one class and 404 in the others.
