package io.aither.quickstart;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

final class QuickstartServerTest {
    @Test
    void shortDocumentsProduceOneChunk() {
        assertEquals(1, QuickstartServer.chunkDocument(
            "doc-1",
            "overview.md",
            "Aither embeds AI in host applications."
        ).size());
    }

    @Test
    void longDocumentsStopAfterTheFinalOverlappingChunk() {
        assertEquals(3, QuickstartServer.chunkDocument(
            "doc-1",
            "large.txt",
            "x".repeat(2_500)
        ).size());
    }
}
