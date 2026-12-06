package io.aither.sdk;

public final class AitheronExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Say hello briefly." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .enableAitherons()
            .build()
            .start()) {
            try (Aitheron aitheron = runtime.createAitheron(
                AitheronConfig.builder()
                    .name("assistant")
                    .instructions("You are a helpful assistant.")
                    .build()
            )) {
                ChatResponse response = aitheron.chat(
                    ChatMessage.user(input)
                );
                System.out.println(response.message().content());
            }
        }
    }
}
