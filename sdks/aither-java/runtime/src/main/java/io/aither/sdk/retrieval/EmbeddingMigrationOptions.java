package io.aither.sdk.retrieval;

import org.jspecify.annotations.Nullable;

/**
 * Options for inspecting or migrating the embedding index after an
 * embedding model change.
 *
 * @param source old VectorStore configuration to inspect or migrate
 *     from, or {@code null} for the configured store in place; an
 *     outbox source is rejected by the Runtime
 * @param batchSize scan page and embedding batch size, or {@code null}
 *     for the Runtime default of 32
 * @param model expected embedding model, provided with
 *     {@code dimensions} as an assertion the Runtime verifies against
 *     the configured embedding provider before scanning or writing
 * @param dimensions expected embedding dimensions, provided with
 *     {@code model} and verified the same way
 * @param deleteStale with a source, delete migrated entries that are
 *     still on the old model in the source after success
 */
public record EmbeddingMigrationOptions(
    @Nullable VectorStoreConfig source,
    @Nullable Integer batchSize,
    @Nullable String model,
    @Nullable Integer dimensions,
    boolean deleteStale
) {
    /** Validates the migration options. */
    public EmbeddingMigrationOptions {
        if (batchSize != null && batchSize <= 0) {
            throw new IllegalArgumentException("batchSize must be positive");
        }
        if ((model == null) != (dimensions == null)) {
            throw new IllegalArgumentException(
                "model and dimensions must be provided together"
            );
        }
        if (model != null && model.isBlank()) {
            throw new IllegalArgumentException("model must not be blank");
        }
        if (dimensions != null && dimensions <= 0) {
            throw new IllegalArgumentException("dimensions must be positive");
        }
        if (deleteStale && source == null) {
            throw new IllegalArgumentException(
                "deleteStale requires a source VectorStore"
            );
        }
    }

    /** Returns options that inspect or reindex the configured store. */
    public static EmbeddingMigrationOptions defaults() {
        return new EmbeddingMigrationOptions(null, null, null, null, false);
    }

    /** Returns a builder for migration options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Builder for {@link EmbeddingMigrationOptions}. */
    public static final class Builder {
        private VectorStoreConfig source;
        private Integer batchSize;
        private String model;
        private Integer dimensions;
        private boolean deleteStale;

        private Builder() {}

        /** Sets the old VectorStore configuration to migrate from. */
        public Builder source(VectorStoreConfig source) {
            this.source = source;
            return this;
        }

        /** Sets the scan page and embedding batch size. */
        public Builder batchSize(Integer batchSize) {
            this.batchSize = batchSize;
            return this;
        }

        /** Sets the expected embedding model and dimensions. */
        public Builder expectedEmbedding(String model, Integer dimensions) {
            this.model = model;
            this.dimensions = dimensions;
            return this;
        }

        /** Deletes stale source copies after a successful migration. */
        public Builder deleteStale(boolean deleteStale) {
            this.deleteStale = deleteStale;
            return this;
        }

        /** Validates and builds the options. */
        public EmbeddingMigrationOptions build() {
            return new EmbeddingMigrationOptions(
                source, batchSize, model, dimensions, deleteStale
            );
        }
    }
}
