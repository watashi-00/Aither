package io.aither.sdk;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

public final class JniBoundarySmokeTest {
    public static void main(String[] args) {
        String input = "Olá, mundo 🌍";
        try (AitherRuntime ignored = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .build()) {
        }

        try (AitherRuntime runtime = AitherRuntime.builder()
            .runtimeBootstrap("sdks/test-fixtures/lua/echo_bootstrap.lua")
            .hostConfiguration(Map.of("model", "host-selected-echo-model"))
            .build()) {
            Map<String, Object> inputValue = Map.of(
                "text", input,
                "enabled", true,
                "score", 12.5,
                "items", List.of("value", List.of())
            );
            Object echoed = runtime.invoke("echo", inputValue);
            if (!(echoed instanceof Map<?, ?> values)
                || !input.equals(values.get("text"))
                || !Boolean.TRUE.equals(values.get("enabled"))
                || !Double.valueOf(12.5).equals(values.get("score"))
                || !(values.get("items") instanceof List<?> items)
                || !items.equals(List.of("value", List.of()))) {
                throw new AssertionError("Generic values did not round-trip through Lua");
            }
            if (runtime.invoke("echo", (Object)null) != null) {
                throw new AssertionError("Null did not round-trip through Lua");
            }

            AitherRuntime.ChatResponse response = runtime.chat(
                List.of(AitherRuntime.ChatMessage.user(input))
            );
            if (!input.equals(response.message().content())) {
                throw new AssertionError("JNI changed UTF-8 message content");
            }
            if (!"host-selected-echo-model".equals(response.model())) {
                throw new AssertionError("Host configuration did not reach Lua bootstrap");
            }
            if (response.usage() == null
                || response.usage().promptTokens() != 1L
                || response.usage().completionTokens() != 2L
                || response.usage().totalTokens() != 3L) {
                throw new AssertionError("Chat usage was not converted to its Java type");
            }

            AitherRuntime.Embedding embedding = runtime.embed(input);
            if (!"host-selected-echo-model".equals(embedding.model())
                || embedding.dimensions() != 2
                || embedding.vector().get(0) != input.getBytes(StandardCharsets.UTF_8).length
                || embedding.vector().get(1) != 0.5) {
                throw new AssertionError("Embedding response was not converted to its Java type");
            }
        }

        System.out.println("Java/JNI configuration and UTF-8 smoke test passed.");
    }
}
