package io.aither.sdk.retrieval;

/**
 * Outcome of pruning VectorStore tombstones past the retention window.
 *
 * @param pruned tombstones removed for being older than the window
 * @param backfilled tombstones recorded before timestamps existed
 *     that gained a deletion time instead of being dropped
 */
public record PruneTombstonesResult(long pruned, long backfilled) {
    /** Validates the values returned by the Runtime. */
    public PruneTombstonesResult {
        if (pruned < 0 || backfilled < 0) {
            throw new IllegalArgumentException(
                "Prune counts must be non-negative"
            );
        }
    }
}
