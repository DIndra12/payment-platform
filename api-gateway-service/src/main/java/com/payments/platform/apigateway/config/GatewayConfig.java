package com.payments.platform.apigateway.config;

import com.payments.platform.apigateway.filter.JwtAuthenticationFilter;
import com.payments.platform.apigateway.filter.RateLimitFilter;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.cloud.gateway.route.RouteLocator;
import org.springframework.cloud.gateway.route.builder.RouteLocatorBuilder;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.http.HttpStatus;

/**
 * Gateway Configuration
 *
 * This defines:
 * 1. Routes: Which URL patterns go to which services
 * 2. Filters: What security/rate-limiting to apply
 *
 * Request Flow for each route:
 *
 *   1. Request arrives: GET /api/v1/accounts/123
 *   2. Gateway checks routes (does it match any pattern?)
 *   3. Matching route: /api/v1/accounts/** → account-service:8081
 *   4. Apply filters in order:
 *      a. JwtAuthenticationFilter: Validate JWT token
 *      b. RateLimitFilter: Check rate limit
 *   5. Forward request to: http://account-service:8081/api/v1/accounts/123
 *   6. Get response from service
 *   7. Return response to client
 *
 * Why order matters?
 *
 * JwtAuthenticationFilter first:
 *   └─ Adds X-User-Id header (needed by rate limit filter)
 *
 * RateLimitFilter second:
 *   └─ Uses X-User-Id header to track rate limits per user
 *
 * If we reversed them, rate limit filter wouldn't have user ID!
 */
@Configuration
@Slf4j
public class GatewayConfig {

    @Autowired
    private JwtAuthenticationFilter jwtAuthenticationFilter;

    @Autowired
    private RateLimitFilter rateLimitFilter;

    // Backend URLs default to localhost because start-all runs the services on the host.
    // Override (e.g. ACCOUNT_SERVICE_URL=http://account-service:8081) when running in containers.
    @Value("${services.account.url:http://localhost:8081}")
    private String accountServiceUrl;

    @Value("${services.payment.url:http://localhost:8083}")
    private String paymentServiceUrl;

    @Value("${services.fraud.url:http://localhost:8082}")
    private String fraudServiceUrl;

    @Value("${services.notification.url:http://localhost:8084}")
    private String notificationServiceUrl;

    @Value("${services.transaction-history.url:http://localhost:8085}")
    private String transactionHistoryServiceUrl;

    /**
     * Define all gateway routes
     *
     * Routes map URL patterns to backend services.
     *
     * Pattern: /api/v1/accounts/** means:
     * - /api/v1/accounts/123 ✓ matches
     * - /api/v1/accounts/123/balance ✓ matches
     * - /api/v1/payments/456 ✗ doesn't match
     *
     * @param builder Spring Cloud Gateway route builder
     * @return RouteLocator with all routes defined
     */
    @Bean
    public RouteLocator routeLocator(RouteLocatorBuilder builder) {
        log.info("Initializing gateway routes...");

        return builder.routes()

                // Route 0: Internal-only operations. Must stay first (routes match in order).
                //
                // These endpoints exist for service-to-service calls (payment-service's saga calls
                // account debit/credit and fraud evaluation directly, not through the gateway).
                // Letting an authenticated end user reach them would allow moving money without a
                // payment record or fraud check. JWT is validated first, so unauthenticated callers
                // still get 401; authenticated callers get 403 and the request never reaches a backend.
                .route("internal-only", r -> r
                        .path("/api/v1/accounts/*/debit",
                              "/api/v1/accounts/*/credit",
                              "/api/v1/risk/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter((exchange, chain) -> {
                                    log.warn("Blocked external call to internal endpoint {} {}",
                                            exchange.getRequest().getMethod(),
                                            exchange.getRequest().getPath());
                                    exchange.getResponse().setStatusCode(HttpStatus.FORBIDDEN);
                                    return exchange.getResponse().setComplete();
                                })
                        )
                        .uri("no://op")
                )

                // Route 1: Account Service
                .route("account-service", r -> r
                        .path("/api/v1/accounts/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter(rateLimitFilter.apply(new RateLimitFilter.Config()))
                        )
                        .uri(accountServiceUrl)
                )

                // Route 2: Payment Service
                .route("payment-service", r -> r
                        .path("/api/v1/payments/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter(rateLimitFilter.apply(new RateLimitFilter.Config()))
                        )
                        .uri(paymentServiceUrl)
                )

                // Route 3: Fraud Service
                .route("fraud-service", r -> r
                        .path("/api/v1/risk/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter(rateLimitFilter.apply(new RateLimitFilter.Config()))
                        )
                        .uri(fraudServiceUrl)
                )

                // Route 4: Notification Service
                .route("notification-service", r -> r
                        .path("/api/v1/notifications/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter(rateLimitFilter.apply(new RateLimitFilter.Config()))
                        )
                        .uri(notificationServiceUrl)
                )

                // Route 5: Transaction History Service
                .route("transaction-history-service", r -> r
                        .path("/api/v1/transactions/**")
                        .filters(f -> f
                                .filter(jwtAuthenticationFilter.apply(new JwtAuthenticationFilter.Config()))
                                .filter(rateLimitFilter.apply(new RateLimitFilter.Config()))
                        )
                        .uri(transactionHistoryServiceUrl)
                )

                // Route 6: Health/Actuator endpoints (no auth required)
                .route("health-check", r -> r
                        .path("/actuator/**")
                        .uri("http://api-gateway-service:8080")
                )

                .build();
    }
}
