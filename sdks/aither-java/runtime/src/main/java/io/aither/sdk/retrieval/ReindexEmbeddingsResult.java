package io.aither.sdk.retrieval;

import java.util.Objects;

/**
 * Outcome of an embedding reindex.
 *
 * @param model embedding model entries were reindexed with
 * @param dimensions embedding dimensions entries were reindexed with
 * @param scanned stored entries scanned in the source
 * @param reindexed entries embedded and upserted into the configured
 *     store
 * @param skippedMatching entries already current in the target with
 *     identical text and metadata, left untouched
 * @param skippedTombstoned source entries skipped because the ID was
 *     deleted from the target store, which recorded a tombstone
 * @param deletedStale source entries deleted after migration when
 *     {@code deleteStale} was set
 */
public record ReindexEmbeddingsResult(
    String model,
    int dimensions,
    long scanned,
    long reindexed,
    long skippedMatching,
    long skippedTombstoned,
    long deletedStale
) {
    /** Validates the values returned by the Runtime. */
    public ReindexEmbeddingsResult {
        Objects.requireNonNull(model, "model");
        if (dimensions <= 0 || scanned < 0 || reindexed < 0
            || skippedMatching < 0 || skippedTombstoned < 0
            || deletedStale < 0
            || reindexed + skippedMatching + skippedTombstoned > scanned
            || deletedStale > scanned) {
            throw new IllegalArgumentException(
                "Reindex counts must be consistent"
            );
        }
    }
}
