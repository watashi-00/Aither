package io.aither.sdk;

import java.util.List;
import java.util.Map;

public final class JniBoundarySmokeTest {
    public static void main(String[] args) {
        String input = "Olá, mundo 🌍";
        AitherRuntime.Config config = new AitherRuntime.Config(
            "sdks/java/examples/echo_bootstrap.lua",
            "src/?.lua;src/?/init.lua",
            "build/native/lua/?.dll",
            Map.of("model", "host-selected-echo-model")
        );

        try (AitherRuntime runtime = AitherRuntime.create(config)) {
            runtime.invokeWithoutResult("start");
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

            Object result = runtime.invoke(
                "chat",
                List.of(Map.of("role", "user", "content", input))
            );
            if (!(result instanceof Map<?, ?> response)
                || !(response.get("message") instanceof Map<?, ?> message)
                || !input.equals(message.get("content"))) {
                throw new AssertionError("JNI changed UTF-8 message content");
            }
            if (!"host-selected-echo-model".equals(response.get("model"))) {
                throw new AssertionError("Host configuration did not reach Lua bootstrap");
            }
            runtime.invokeWithoutResult("stop");
        }

        System.out.println("Java/JNI configuration and UTF-8 smoke test passed.");
    }
}
