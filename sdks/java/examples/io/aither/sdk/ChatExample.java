package io.aither.sdk;

public final class ChatExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Say hello briefly." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .embeddingProvider("ollama", "nomic-embed-text:latest")
            .maxAgents(10_000)
            .timeoutSeconds(90)
            .build()
            .start()) {
            try (AitherRuntime.Agent agent = runtime.createAgent(
                AitherRuntime.AgentConfig.builder()
                    .name("assistant")
                    .instructions("You are a helpful assistant.")
                    .build()
            )) {
                try (ChatStream stream = agent.chatStream(
                    AitherRuntime.ChatMessage.user(input)
                )) {
                    for (AitherRuntime.ChatStreamEvent event : stream) {
                        if (event.type().equals("delta")) {
                            System.out.print(event.content());
                        } else if (event.type().equals("completed")) {
                            System.out.println("\nModel: " + event.response().model());
                        }
                    }
                }
            }

            AitherRuntime.Embedding embedding = runtime.embed(input);
            System.out.printf(
                "Embedding model: %s (%d dimensions)%n",
                embedding.model(),
                embedding.dimensions()
            );
        }
    }
}
