package io.aither.quickstart;

import static org.junit.jupiter.api.Assertions.assertEquals;

import io.aither.sdk.retrieval.Document;
import java.util.List;
import org.junit.jupiter.api.Test;

final class QuickstartServerTest {
    @Test
    void shortDocumentsProduceOneChunk() {
        List<Document> chunks = QuickstartServer.chunkDocument(
            "doc-1", "overview.md", "A short document.");

        assertEquals(1, chunks.size());
        assertEquals("doc-1:0", chunks.get(0).id());
        assertEquals("A short document.", chunks.get(0).text());
    }

    @Test
    void longDocumentsStopAfterTheFinalOverlappingChunk() {
        List<Document> chunks = QuickstartServer.chunkDocument(
            "doc-1", "large.txt", "x".repeat(2_500));

        assertEquals(3, chunks.size());
        assertEquals(
            List.of("doc-1:0", "doc-1:1", "doc-1:2"),
            chunks.stream().map(Document::id).toList()
        );
        assertEquals(340, chunks.get(2).text().length());
    }
}
