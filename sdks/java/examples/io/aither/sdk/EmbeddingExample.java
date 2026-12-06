package io.aither.sdk;

public final class EmbeddingExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Text to embed." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .embeddingProvider("ollama", "nomic-embed-text:latest")
            .timeoutSeconds(90)
            .build()
            .start()) {
            AitherRuntime.Embedding embedding = runtime.embed(input);
            System.out.printf(
                "Embedding model: %s (%d dimensions)%n",
                embedding.model(),
                embedding.dimensions()
            );
        }
    }
}
