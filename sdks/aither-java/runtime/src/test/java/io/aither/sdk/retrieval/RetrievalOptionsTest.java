package io.aither.sdk.retrieval;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.LinkedHashMap;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class RetrievalOptionsTest {
    @Test
    void chunkingRequiresPositiveWindowAndSmallerOverlap() {
        assertEquals(0, ChunkingOptions.of(1000).overlapChars());
        assertEquals(100, ChunkingOptions.of(1000, 100).overlapChars());
        assertThrows(
            IllegalArgumentException.class,
            () -> ChunkingOptions.of(0)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> ChunkingOptions.of(100, 100)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> ChunkingOptions.of(100, -1)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> ChunkingOptions.builder().build()
        );
    }

    @Test
    void indexOptionsDefaultToUnchunked() {
        assertNull(IndexDocumentsOptions.defaults().chunking());
        assertNull(IndexDocumentsOptions.defaults().embeddingBatchSize());
        assertThrows(
            IllegalArgumentException.class,
            () -> IndexDocumentsOptions.builder().embeddingBatchSize(0).build()
        );
    }

    @Test
    void retrieveOptionsValidateLimitAndFilter() {
        RetrieveOptions options = RetrieveOptions.builder()
            .limit(5)
            .filter("tenant", "acme")
            .filter("priority", 2)
            .filter("archived", false)
            .build();
        assertEquals(5, options.limit());
        assertEquals(
            Map.of("tenant", "acme", "priority", 2, "archived", false),
            options.filter()
        );
        assertNull(RetrieveOptions.of(5).filter());
        assertNull(RetrieveOptions.of(5).minScore());

        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(0)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, Map.of())
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, Map.of("bad.key", "value"))
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, Map.of("tenant", Map.of()))
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, Map.of("score", Double.NaN))
        );
        Map<String, Object> nullValue = new LinkedHashMap<>();
        nullValue.put("tenant", null);
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, nullValue)
        );
    }

    @Test
    void retrieveOptionsValidateMinScore() {
        RetrieveOptions options = RetrieveOptions.builder()
            .limit(5)
            .filter("tenant", "acme")
            .minScore(0.5)
            .build();
        assertEquals(0.5, options.minScore());
        assertEquals(
            -1.25,
            RetrieveOptions.of(5, null, -1.25).minScore()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder().limit(1)
                .minScore(Double.NaN).build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.of(5, null, Double.POSITIVE_INFINITY)
        );
    }

    @Test
    void retrieveFilterIsCopied() {
        Map<String, Object> filter = new LinkedHashMap<>();
        filter.put("tenant", "acme");
        RetrieveOptions options = RetrieveOptions.of(5, filter);
        filter.put("tenant", "other");
        assertEquals("acme", options.filter().get("tenant"));
        assertThrows(
            UnsupportedOperationException.class,
            () -> options.filter().put("tenant", "other")
        );
    }
}
