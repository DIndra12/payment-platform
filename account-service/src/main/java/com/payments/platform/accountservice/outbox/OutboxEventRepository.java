package com.payments.platform.accountservice.outbox;

import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import java.util.List;

public interface OutboxEventRepository extends JpaRepository<OutboxEvent, Long> {

    List<OutboxEvent> findByPublishedFalse();

    /**
     * Claims the next batch of unpublished rows for this transaction.
     *
     * <p>{@code FOR UPDATE SKIP LOCKED} makes the claim exclusive: a row locked by
     * another instance's open transaction is skipped rather than waited on, so
     * several replicas can poll the same table without publishing the same row twice.
     * Must be called inside a transaction; the locks are released on commit/rollback.
     */
    @Query(value = """
            SELECT * FROM outbox_event
            WHERE published = false
            ORDER BY id
            LIMIT :batchSize
            FOR UPDATE SKIP LOCKED
            """, nativeQuery = true)
    List<OutboxEvent> lockNextBatch(@Param("batchSize") int batchSize);
}
