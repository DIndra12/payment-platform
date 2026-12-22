package com.payments.platform.paymentservice.integration.outbox;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.payments.platform.paymentservice.outbox.OutboxEvent;
import com.payments.platform.paymentservice.outbox.OutboxEventRepository;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.testcontainers.containers.PostgreSQLContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.stream.Collectors;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Proves that two outbox publishers (two service instances) cannot claim the same rows.
 *
 * <p>Instance A opens a transaction and claims a batch. While A's transaction is still open,
 * instance B (another thread and connection) claims a batch: it must skip A's rows instead of
 * blocking on them or returning them.
 */
@SpringBootTest
@Testcontainers
@ActiveProfiles("test")
class OutboxLockingTest {

    @Container
    @ServiceConnection
    static PostgreSQLContainer<?> postgres = new PostgreSQLContainer<>("postgres:16-alpine");

    @Autowired
    private OutboxEventRepository repository;

    @Autowired
    private PlatformTransactionManager transactionManager;

    @Autowired
    private ObjectMapper objectMapper;

    private ExecutorService otherInstance;

    @BeforeEach
    void setUp() throws Exception {
        repository.deleteAll();
        for (int i = 1; i <= 4; i++) {
            OutboxEvent event = new OutboxEvent();
            event.setAggregateId("agg-" + i);
            event.setAggregateType("Payment");
            event.setEventType("payment.initiated");
            event.setPayload(objectMapper.readTree("{\"n\":" + i + "}"));
            repository.save(event);
        }
        otherInstance = Executors.newSingleThreadExecutor();
    }

    @AfterEach
    void tearDown() {
        otherInstance.shutdownNow();
        repository.deleteAll();
    }

    @Test
    @DisplayName("a second instance skips rows locked by the first instead of claiming them")
    void concurrentClaimsAreDisjoint() {
        TransactionTemplate tx = new TransactionTemplate(transactionManager);

        Set<Long> claimedByA = new HashSet<>();
        Set<Long> claimedByB = new HashSet<>();

        tx.executeWithoutResult(statusA -> {
            claimedByA.addAll(ids(repository.lockNextBatch(2)));

            // Instance B runs while A's transaction (and its row locks) is still open.
            try {
                claimedByB.addAll(otherInstance.submit(() ->
                        new TransactionTemplate(transactionManager).execute(statusB ->
                                ids(repository.lockNextBatch(10)))
                ).get(10, TimeUnit.SECONDS));
            } catch (Exception e) {
                throw new AssertionError("Instance B must not block or fail on rows locked by A", e);
            }
        });

        assertThat(claimedByA).hasSize(2);
        assertThat(claimedByB).hasSize(2);
        assertThat(claimedByA).doesNotContainAnyElementsOf(claimedByB);
    }

    @Test
    @DisplayName("rows are claimable again after the claiming transaction rolls back")
    void rowsAreReleasedOnRollback() {
        TransactionTemplate tx = new TransactionTemplate(transactionManager);

        tx.executeWithoutResult(status -> {
            assertThat(repository.lockNextBatch(10)).hasSize(4);
            status.setRollbackOnly();
        });

        List<OutboxEvent> again = tx.execute(status -> repository.lockNextBatch(10));
        assertThat(again).hasSize(4);
    }

    private static Set<Long> ids(List<OutboxEvent> events) {
        return events.stream().map(OutboxEvent::getId).collect(Collectors.toSet());
    }
}
