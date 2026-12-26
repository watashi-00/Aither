package io.aither.sdk.retrieval;

import java.util.List;
import java.util.Objects;
import org.jspecify.annotations.Nullable;

/**
 * How stored entries line up with the current embedding model. Search
 * filters by model and dimensions, so {@code stale} entries are
 * orphaned until they are reindexed.
 *
 * @param model current embedding model
 * @param dimensions current embedding dimensions
 * @param total stored entries scanned
 * @param matching entries already on the current model and dimensions
 * @param stale entries search cannot match with the current model
 * @param tombstones tombstoned IDs recorded in the scanned store
 * @param staleModels stale entries grouped by model and dimensions
 * @param storeDimensions fixed dimensions of the configured store, or
 *     {@code null} when it accepts any dimensions
 * @param targetAcceptsDimensions false when the configured store is
 *     fixed at other dimensions and a new store must be configured
 */
public record EmbeddingIndexStatus(
    String model,
    int dimensions,
    long total,
    long matching,
    long stale,
    long tombstones,
    List<StaleModel> staleModels,
    @Nullable Integer storeDimensions,
    boolean targetAcceptsDimensions
) {
    /** Validates the values returned by the Runtime. */
    public EmbeddingIndexStatus {
        Objects.requireNonNull(model, "model");
        Objects.requireNonNull(staleModels, "staleModels");
        staleModels = List.copyOf(staleModels);
        if (dimensions <= 0 || total < 0 || matching < 0 || stale < 0
            || tombstones < 0
            || matching + stale != total) {
            throw new IllegalArgumentException(
                "Embedding index counts must be consistent"
            );
        }
        if (storeDimensions != null && storeDimensions <= 0) {
            throw new IllegalArgumentException(
                "storeDimensions must be positive when present"
            );
        }
    }

    /**
     * Stale entries sharing one old embedding model.
     *
     * @param model old embedding model
     * @param dimensions old embedding dimensions
     * @param count entries on that model and dimensions
     */
    public record StaleModel(String model, int dimensions, long count) {
        /** Validates the stale model group. */
        public StaleModel {
            Objects.requireNonNull(model, "model");
            if (dimensions <= 0 || count <= 0) {
                throw new IllegalArgumentException(
                    "Stale model dimensions and count must be positive"
                );
            }
        }
    }
}
