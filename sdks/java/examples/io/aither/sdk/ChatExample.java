package io.aither.sdk;

import java.util.List;
import java.util.Map;

public final class ChatExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Say hello briefly." : String.join(" ", args);
        Map<String, Object> config = Map.of(
            "max_agents", 1,
            "debug", false,
            "timeout", 90,
            "chat", Map.of(
                "provider", "ollama",
                "mode", "local",
                "model", "llama3.2:latest"
            ),
            "embedding", Map.of(
                "provider", "ollama",
                "mode", "local",
                "model", "nomic-embed-text:latest"
            )
        );
        AitherRuntime.Config runtimeConfig = new AitherRuntime.Config(
            "examples/native_shim_bootstrap.lua",
            "src/?.lua;src/?/init.lua",
            "build/native/lua/?.dll",
            config
        );

        try (AitherRuntime runtime = AitherRuntime.create(runtimeConfig)) {
            runtime.invokeWithoutResult("start");
            Map<?, ?> response = requireMap(runtime.invoke(
                "chat",
                List.of(Map.of("role", "user", "content", input))
            ));
            Map<?, ?> message = requireMap(response.get("message"));
            System.out.println(message.get("content"));
            System.out.println("Model: " + response.get("model"));

            Map<?, ?> embedding = requireMap(runtime.invoke("embed", input));
            Object vector = embedding.get("vector");
            if (!(vector instanceof List<?> values)) {
                throw new IllegalStateException("Embedding result has no vector");
            }
            System.out.printf(
                "Embedding model: %s (%d dimensions)%n",
                embedding.get("model"),
                values.size()
            );
            runtime.invokeWithoutResult("stop");
        }
    }

    private static Map<?, ?> requireMap(Object value) {
        if (value instanceof Map<?, ?> map) {
            return map;
        }
        throw new IllegalStateException("Expected a map result from the Runtime");
    }
}
