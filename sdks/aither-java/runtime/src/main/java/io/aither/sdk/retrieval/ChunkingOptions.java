package io.aither.sdk.retrieval;

/**
 * Chunking applied by the Runtime while indexing documents.
 *
 * <p>Each chunk receives the stable ID {@code <document id>#chunk-<n>}
 * (1-based) and inherits the document metadata plus
 * {@code aither_source_id}, {@code aither_chunk_index},
 * {@code aither_chunk_count}, and byte offsets
 * {@code aither_chunk_start}/{@code aither_chunk_end}. Boundaries prefer
 * the last whitespace in the second half of the window and never split a
 * UTF-8 continuation byte. Chunked indexing requires a VectorStore with
 * {@code delete_matching} support so stale chunks are removed when a
 * document is reindexed, and the indexing call returns the number of
 * indexed chunks.</p>
 *
 * @param maxChars chunk window size, measured in bytes; must be positive
 * @param overlapChars bytes shared with the previous chunk; must be
 *     non-negative and smaller than {@code maxChars}
 */
public record ChunkingOptions(int maxChars, int overlapChars) {
    /** Validates the chunking options. */
    public ChunkingOptions {
        if (maxChars <= 0) {
            throw new IllegalArgumentException("maxChars must be positive");
        }
        if (overlapChars < 0 || overlapChars >= maxChars) {
            throw new IllegalArgumentException(
                "overlapChars must be non-negative and smaller than maxChars"
            );
        }
    }

    /** Returns chunking options without overlap. */
    public static ChunkingOptions of(int maxChars) {
        return new ChunkingOptions(maxChars, 0);
    }

    /** Returns chunking options with the given overlap. */
    public static ChunkingOptions of(int maxChars, int overlapChars) {
        return new ChunkingOptions(maxChars, overlapChars);
    }

    /** Returns a builder for chunking options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Builder for {@link ChunkingOptions}. */
    public static final class Builder {
        private int maxChars;
        private int overlapChars;

        private Builder() {}

        /** Sets the chunk window size, measured in bytes. */
        public Builder maxChars(int maxChars) {
            this.maxChars = maxChars;
            return this;
        }

        /** Sets the bytes shared with the previous chunk. */
        public Builder overlapChars(int overlapChars) {
            this.overlapChars = overlapChars;
            return this;
        }

        /** Validates and builds the options. */
        public ChunkingOptions build() {
            return new ChunkingOptions(maxChars, overlapChars);
        }
    }
}
