package io.aither.sdk.retrieval;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.HashMap;
import java.util.Map;
import org.junit.jupiter.api.Test;

class RetrieveOptionsTest {
    @Test
    void buildsWithFilterAndMinScore() {
        RetrieveOptions options = RetrieveOptions.builder(5)
            .filter(Map.of("tenant", "acme"))
            .minScore(0.5)
            .build();
        assertEquals(5, options.limit());
        assertEquals("acme", options.filter().get("tenant"));
        assertEquals(0.5, options.minScore());
    }

    @Test
    void limitOnlyLeavesFilterAndMinScoreUnset() {
        RetrieveOptions options = RetrieveOptions.limit(3);
        assertEquals(3, options.limit());
        assertNull(options.filter());
        assertNull(options.minScore());
    }

    @Test
    void rejectsInvalidValues() {
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.limit(0)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder(1).minScore(Double.NaN).build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder(1)
                .minScore(Double.POSITIVE_INFINITY)
                .build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder(1).filter(Map.of()).build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder(1)
                .filter(Map.of("bad key", "acme"))
                .build()
        );
        Map<String, Object> nested = new HashMap<>();
        nested.put("tenant", Map.of("nested", true));
        assertThrows(
            IllegalArgumentException.class,
            () -> RetrieveOptions.builder(1).filter(nested).build()
        );
    }

    @Test
    void filterIsCopiedAndImmutable() {
        Map<String, Object> filter = new HashMap<>();
        filter.put("tenant", "acme");
        RetrieveOptions options =
            RetrieveOptions.builder(1).filter(filter).build();
        filter.put("tenant", "other");
        assertEquals("acme", options.filter().get("tenant"));
        assertThrows(
            UnsupportedOperationException.class,
            () -> options.filter().put("tenant", "other")
        );
    }
}
