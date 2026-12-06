package io.aither.sdk.examples;

import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.runtime.AitherRuntime;

public final class EmbeddingExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Text to embed." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .embeddingProvider("ollama", "nomic-embed-text:latest")
            .timeoutSeconds(90)
            .build()
            .start()) {
            Embedding embedding = runtime.embed(input);
            System.out.printf(
                "Embedding model: %s (%d dimensions)%n",
                embedding.model(),
                embedding.dimensions()
            );
        }
    }
}
