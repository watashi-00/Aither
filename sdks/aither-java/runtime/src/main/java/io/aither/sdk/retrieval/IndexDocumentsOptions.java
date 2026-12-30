package io.aither.sdk.retrieval;

import org.jspecify.annotations.Nullable;

/**
 * Options for indexing documents.
 *
 * <p>Chunking is opt-in: without it, each document is indexed as one
 * entry and the indexing call returns the number of indexed documents.
 * With chunking, the call returns the number of indexed chunks.
 * Embedding and upsert run in batches of at most
 * {@code embeddingBatchSize} inputs; if a later batch fails, earlier
 * batches remain indexed and the error propagates, so a failed call is
 * not atomic across batches and stale-chunk cleanup does not run.</p>
 *
 * @param chunking chunking options, or {@code null} to index each
 *     document as a single entry
 * @param embeddingBatchSize maximum inputs per embedding batch, or
 *     {@code null} for the Runtime default of 32
 */
public record IndexDocumentsOptions(
    @Nullable ChunkingOptions chunking,
    @Nullable Integer embeddingBatchSize
) {
    /** Validates the indexing options. */
    public IndexDocumentsOptions {
        if (embeddingBatchSize != null && embeddingBatchSize <= 0) {
            throw new IllegalArgumentException(
                "embeddingBatchSize must be positive"
            );
        }
    }

    /** Returns options that index each document as a single entry. */
    public static IndexDocumentsOptions defaults() {
        return new IndexDocumentsOptions(null, null);
    }

    /** Returns a builder for indexing options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Builder for {@link IndexDocumentsOptions}. */
    public static final class Builder {
        private ChunkingOptions chunking;
        private Integer embeddingBatchSize;

        private Builder() {}

        /** Enables Runtime chunking with the given options. */
        public Builder chunking(ChunkingOptions chunking) {
            this.chunking = chunking;
            return this;
        }

        /** Sets the maximum inputs per embedding batch. */
        public Builder embeddingBatchSize(Integer embeddingBatchSize) {
            this.embeddingBatchSize = embeddingBatchSize;
            return this;
        }

        /** Validates and builds the options. */
        public IndexDocumentsOptions build() {
            return new IndexDocumentsOptions(chunking, embeddingBatchSize);
        }
    }
}
