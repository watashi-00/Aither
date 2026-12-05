package io.aither.sdk;

import java.util.List;

public final class ChatExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Say hello briefly." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .embeddingProvider("ollama", "nomic-embed-text:latest")
            .timeoutSeconds(90)
            .build()) {
            AitherRuntime.ChatResponse response = runtime.chat(
                List.of(AitherRuntime.ChatMessage.user(input))
            );
            System.out.println(response.message().content());
            System.out.println("Model: " + response.model());

            AitherRuntime.Embedding embedding = runtime.embed(input);
            System.out.printf(
                "Embedding model: %s (%d dimensions)%n",
                embedding.model(),
                embedding.dimensions()
            );
        }
    }
}
