package io.aither.sdk.runtime;

import org.jspecify.annotations.Nullable;

/**
 * Immutable status for one configured persistent store.
 *
 * @param pending number of operations waiting for delivery
 * @param failed number of pending operations that have failed at least once
 * @param oldestPendingSequence oldest pending operation sequence, or {@code null}
 * @param lastError most recent delivery or persistence error, or {@code null}
 * @param bytes current serialized outbox size
 * @param maxBytes maximum serialized outbox size, or {@code null} when unbounded
 */
public record PersistenceStatus(
    long pending,
    long failed,
    @Nullable Long oldestPendingSequence,
    @Nullable String lastError,
    long bytes,
    @Nullable Long maxBytes
) {
    /** Validates the values returned by a persistence provider. */
    public PersistenceStatus {
        if (pending < 0 || failed < 0 || failed > pending || bytes < 0) {
            throw new IllegalArgumentException(
                "Persistence counts and byte sizes must be non-negative and consistent"
            );
        }
        if (oldestPendingSequence != null && oldestPendingSequence <= 0) {
            throw new IllegalArgumentException(
                "oldestPendingSequence must be positive when present"
            );
        }
        if (maxBytes != null && maxBytes <= 0) {
            throw new IllegalArgumentException("maxBytes must be positive when present");
        }
    }
}
