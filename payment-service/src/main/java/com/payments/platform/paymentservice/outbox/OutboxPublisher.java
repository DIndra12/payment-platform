package com.payments.platform.paymentservice.outbox;

import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;

/**
 * Polls unpublished outbox rows and pushes them to Kafka.
 *
 * <p>Requires {@code @EnableScheduling} on the application class to run at all.
 * <p>Disabled in test profiles via {@code outbox.publisher.enabled=false}.
 *
 * <p><b>Multiple instances:</b> each poll runs in one transaction and claims its batch with
 * {@code SELECT ... FOR UPDATE SKIP LOCKED}, so replicas never publish the same row. The row
 * locks are held while the batch is sent, which is why the batch size is capped.
 * Rows claimed by different instances may reach Kafka out of order relative to each other;
 * consumers must not depend on cross-instance ordering (they dedupe on {@code eventId}).
 */
@Slf4j
@Service
@ConditionalOnProperty(
    name = "outbox.publisher.enabled",
    havingValue = "true",
    matchIfMissing = true  // Enabled by default in production
)
public class OutboxPublisher {

    private final OutboxEventRepository repository;
    private final OutboxSender outboxSender;
    private final int batchSize;

    public OutboxPublisher(OutboxEventRepository repository,
                           OutboxSender outboxSender,
                           @Value("${outbox.publisher.batch-size:100}") int batchSize) {
        this.repository = repository;
        this.outboxSender = outboxSender;
        this.batchSize = batchSize;
    }

    @Scheduled(fixedDelay = 5000) // every 5 seconds
    @Transactional
    public void publishEvents() {
        List<OutboxEvent> events = repository.lockNextBatch(batchSize);
        for (OutboxEvent event : events) {
            try {
                // eventType doubles as the topic name; aggregateId becomes the message
                // key so all events for one payment share a partition and stay ordered.
                outboxSender.send(event.getEventType(), event.getAggregateId(), event.getPayload().toString());
                event.setPublished(true);
                repository.save(event);
            } catch (Exception e) {
                // Stop the batch but keep the rows already sent: the exception must not
                // escape, or the transaction would roll back their published flag and
                // they would be sent again. The failed row stays unpublished and is
                // retried on the next poll.
                log.error("Failed to publish outbox event {} (id {}); will retry on next poll",
                        event.getEventType(), event.getId(), e);
                break;
            }
        }
    }
}
