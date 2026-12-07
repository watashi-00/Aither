package io.aither.sdk.retrieval;

import java.util.Objects;

/**
 * A document returned by a VectorStore, with its adapter-defined score.
 *
 * @param document matched document
 * @param score finite adapter-defined relevance score
 */
public record VectorSearchResult(Document document, double score) {
    public VectorSearchResult {
        Objects.requireNonNull(document, "document");
        if (!Double.isFinite(score)) {
            throw new IllegalArgumentException("Vector search score must be finite");
        }
    }
}
