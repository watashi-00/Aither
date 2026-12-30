package io.aither.sdk.runtime;

import org.jspecify.annotations.Nullable;

/**
 * Immutable result of one persistence retry pass for a configured store.
 *
 * @param attempted number of pending operations whose delivery was attempted
 * @param delivered number of operations confirmed delivered in this pass
 * @param remaining number of operations still waiting for delivery
 * @param lastError most recent delivery or persistence error, or {@code null}
 */
public record PersistenceRetryResult(
    long attempted,
    long delivered,
    long remaining,
    @Nullable String lastError
) {
    /** Validates the values returned by a persistence provider. */
    public PersistenceRetryResult {
        if (attempted < 0 || delivered < 0 || delivered > attempted || remaining < 0) {
            throw new IllegalArgumentException(
                "Persistence retry counts must be non-negative and consistent"
            );
        }
    }
}
