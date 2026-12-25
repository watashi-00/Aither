package io.aither.quickstart;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.util.List;
import org.junit.jupiter.api.Test;

final class QuickstartServerTest {
    @Test
    void indexingUsesRuntimeChunking() {
        assertEquals(1_200, QuickstartServer.INDEX_OPTIONS.chunking().maxChars());
        assertEquals(120, QuickstartServer.INDEX_OPTIONS.chunking().overlapChars());
    }

    @Test
    void chunkIdsFollowTheRuntimeChunkIdFormat() {
        assertEquals(
            List.of("doc-1#chunk-1"),
            QuickstartServer.chunkIds("doc-1", 1)
        );
        assertEquals(
            List.of("doc-1#chunk-1", "doc-1#chunk-2", "doc-1#chunk-3"),
            QuickstartServer.chunkIds("doc-1", 3)
        );
    }
}
