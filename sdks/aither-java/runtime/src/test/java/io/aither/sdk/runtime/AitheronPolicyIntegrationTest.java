package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class AitheronPolicyIntegrationTest {

    @Test
    void rejectsUnknownNamedProvider() {
        String modulePath = fixturePath("policy_test_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("policy-test-model")
                .build())
            .enableAitherons()
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            assertThrows(
                IllegalStateException.class,
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("agent-with-unknown-provider")
                    .instructions("instructions")
                    .provider("nonexistent-provider")
                    .build())
            );
        }
    }

    @Test
    void acceptsContextBudgetAndChats() {
        String modulePath = fixturePath("policy_test_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("policy-test-model")
                .build())
            .enableAitherons()
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            Aitheron aitheron = runtime.createAitheron(AitheronConfig.builder()
                .name("budget-agent")
                .instructions("instructions")
                .contextBudget(10)
                .build());
            assertEquals(Integer.valueOf(10), aitheron.contextBudget());

            ChatResponse response = aitheron.chat(ChatMessage.user("hello"));
            assertNotNull(response);
            assertNotNull(response.message());
        }
    }

    @Test
    void reportsContextUsage() {
        String modulePath = fixturePath("policy_test_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("policy-test-model")
                .build())
            .enableAitherons()
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            Aitheron aitheron = runtime.createAitheron(AitheronConfig.builder()
                .name("usage-agent")
                .instructions("instructions")
                .contextBudget(100)
                .build());
            assertEquals(Integer.valueOf(100), aitheron.contextBudget());

            aitheron.chat(ChatMessage.user("hello"));

            Integer usage = aitheron.contextUsage();
            assertNotNull(usage);
            assertTrue(usage >= 0);
        }
    }

    @Test
    void chatsThroughDeclaredNamedProvider() {
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("fake")
                .model("default-model")
                .option("script", List.of(Map.of("content", "from default")))
                .build())
            .namedChatProvider("fast", ChatProviderConfig.builder("fake")
                .model("fast-model")
                .option("script", List.of(Map.of("content", "from fast")))
                .build())
            .enableAitherons()
            .build()
            .start()) {

            try (Aitheron aitheron = runtime.createAitheron(AitheronConfig.builder()
                    .name("fast-agent")
                    .instructions("instructions")
                    .provider("fast")
                    .build())) {
                ChatResponse response = aitheron.chat(ChatMessage.user("hello"));
                assertEquals("from fast", response.message().content());
                assertEquals("fast-model", response.model());
            }
        }
    }

    @Test
    void acceptsTokenCounterAndReportsSnapshot() {
        String modulePath = fixturePath("policy_test_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("policy-test-model")
                .build())
            .enableAitherons()
            .tokenCounter(TokenCounter.bytesPerToken(2.0))
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            Aitheron aitheron = runtime.createAitheron(AitheronConfig.builder()
                .name("counted-agent")
                .instructions("instructions")
                .contextBudget(100)
                .tokenCounter(TokenCounter.bytesPerToken(1.0))
                .build());
            assertEquals(1.0, aitheron.tokenCounter().bytesPerToken());

            aitheron.chat(ChatMessage.user("hello"));

            java.util.Map<String, Object> snapshot = aitheron.contextUsageSnapshot();
            assertEquals(0, ((Number) snapshot.get("token_counter_errors")).intValue());
            Object counter = snapshot.get("token_counter");
            assertTrue(counter instanceof java.util.Map<?, ?>);
            assertEquals(
                "bytes_per_token",
                ((java.util.Map<?, ?>) counter).get("kind")
            );
        }
    }

    @Test
    void rejectsDuplicateNamedProviderDeclaration() {
        AitherRuntimeBuilder builder = AitherRuntime.builder()
            .namedChatProvider("fast", "ollama", "fast-model");
        assertThrows(
            IllegalArgumentException.class,
            () -> builder.namedChatProvider("fast", "ollama", "other-model"));
        assertThrows(
            IllegalArgumentException.class,
            () -> builder.namedChatProvider(" ", "ollama", "other-model"));
    }

    @Test
    void rejectsUnknownNamedTokenCounter() {
        String modulePath = fixturePath("policy_test_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("policy-test-model")
                .build())
            .enableAitherons()
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            assertThrows(
                IllegalStateException.class,
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("agent-with-unknown-counter")
                    .instructions("instructions")
                    .tokenCounter(TokenCounter.named("nonexistent-counter"))
                    .build())
            );
        }
    }

    private static Path fixturePath(String name) {
        Path directory = Path.of("").toAbsolutePath();
        while (directory != null) {
            Path candidate = directory.resolve(Path.of("tests", "fixtures", "lua", name));
            if (Files.isRegularFile(candidate)) {
                return candidate;
            }
            directory = directory.getParent();
        }
        throw new IllegalStateException("Could not locate Lua test fixture: " + name);
    }
}
