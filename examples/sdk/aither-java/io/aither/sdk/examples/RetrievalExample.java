package io.aither.sdk.examples;

import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.retrieval.VectorStoreConfig;
import io.aither.sdk.runtime.AitherRuntime;
import java.nio.file.Path;
import java.util.List;

public final class RetrievalExample {
    public static void main(String[] args) {
        Path fixtureRoot = args.length == 0
            ? Path.of("src", "tests", "fixtures")
            : Path.of(args[0]);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .embeddingProvider(EmbeddingProviderConfig.builder("custom")
                .modulePath(fixtureRoot.resolve("custom_chat_provider.lua"))
                .model("example-embedding")
                .build())
            .vectorStore(VectorStoreConfig.builder("memory")
                .modulePath(fixtureRoot.resolve("memory_vector_store.lua"))
                .build())
            .build()
            .start()) {
            int indexed = runtime.indexDocuments(List.of(
                Document.builder()
                    .id("runtime")
                    .text("Aither connects embeddings to a pluggable VectorStore.")
                    .metadata("topic", "runtime")
                    .build(),
                Document.builder()
                    .id("retrieval")
                    .text("Retrieval ranks documents by vector similarity.")
                    .metadata("topic", "retrieval")
                    .build()
            ));

            System.out.printf("Indexed %d documents.%n", indexed);
            for (VectorSearchResult result :
                runtime.retrieve("How does retrieval work?", 2)) {
                System.out.printf(
                    "%s (score %.2f): %s%n",
                    result.document().id(),
                    result.score(),
                    result.document().text()
                );
            }
        }
    }
}
