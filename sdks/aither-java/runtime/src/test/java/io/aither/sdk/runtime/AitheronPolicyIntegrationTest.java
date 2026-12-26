package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.retrieval.VectorStoreConfig;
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
                AitherException.class,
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
                AitherException.class,
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("agent-with-unknown-counter")
                    .instructions("instructions")
                    .tokenCounter(TokenCounter.named("nonexistent-counter"))
                    .build())
            );
        }
    }

    @Test
    void remembersFactsAndReportsCompactionAndMemorySnapshot() {
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("fake")
                .option("script", List.of(Map.of(
                    "content", "Friday deploys.",
                    "match_history_contains",
                    "The customer deploys on Friday afternoons")))
                .build())
            .embeddingProvider(EmbeddingProviderConfig.builder("fake")
                .option("dimensions", 8)
                .build())
            .vectorStore(VectorStoreConfig.builder("memory").build())
            .enableAitherons()
            .maxResidentAitherons(3)
            .build()
            .start()) {

            Aitheron aitheron = runtime.createAitheron(AitheronConfig.builder()
                .name("memory-agent")
                .instructions("instructions")
                .sessionId("user-42")
                .contextBudget(32000)
                .compaction(AitheronCompactionConfig.builder()
                    .summarization(
                        AitheronCompactionConfig.Summarization.DETERMINISTIC)
                    .keepRecentTurns(2)
                    .build())
                .memory(AitheronMemoryConfig.builder()
                    .retrieveLimit(3)
                    .build())
                .build());
            assertEquals(
                AitheronCompactionConfig.Summarization.DETERMINISTIC,
                aitheron.compaction().summarization());
            assertEquals(Integer.valueOf(3), aitheron.memory().retrieveLimit());

            String documentId = aitheron.remember(
                "The customer deploys on Friday afternoons");
            assertTrue(documentId.startsWith("aither-memory:user-42:"),
                documentId);
            assertEquals(documentId, aitheron.remember(
                "The customer deploys on Friday afternoons"));
            assertThrows(
                IllegalArgumentException.class,
                () -> aitheron.remember("  "));

            ChatResponse response = aitheron.chat(
                ChatMessage.user("When does the customer deploy?"));
            assertEquals("Friday deploys.", response.message().content());

            Map<String, Object> snapshot = aitheron.contextUsageSnapshot();
            Map<?, ?> compaction = (Map<?, ?>) snapshot.get("compaction");
            assertEquals(Boolean.TRUE, compaction.get("enabled"));
            assertEquals("deterministic", compaction.get("summarization"));
            assertEquals(2, ((Number) compaction.get("keep_recent_turns"))
                .intValue());
            Map<?, ?> memory = (Map<?, ?>) snapshot.get("memory");
            assertEquals(Boolean.TRUE, memory.get("enabled"));
            assertEquals("explicit", memory.get("write_policy"));
            assertEquals(3, ((Number) memory.get("retrieve_limit")).intValue());
            Map<?, ?> compactionStats =
                (Map<?, ?>) snapshot.get("compaction_stats");
            assertEquals(0, ((Number) compactionStats.get("count")).intValue());
            Map<?, ?> memoryStats = (Map<?, ?>) snapshot.get("memory_stats");
            assertEquals(2, ((Number) memoryStats.get("writes")).intValue());
            assertEquals(1, ((Number) memoryStats.get("retrievals")).intValue());
            assertEquals(1, ((Number) memoryStats.get("retrieved")).intValue());
            List<?> events = (List<?>) snapshot.get("context_events");
            assertEquals(3, events.size());
            assertEquals("memory_write",
                ((Map<?, ?>) events.get(0)).get("type"));
            assertEquals("memory_retrieval",
                ((Map<?, ?>) events.get(2)).get("type"));

            // write_policy off refuses writes while memory stays declared.
            Aitheron readOnly = runtime.createAitheron(AitheronConfig.builder()
                .name("read-only-memory")
                .instructions("instructions")
                .sessionId("user-43")
                .memory(AitheronMemoryConfig.builder()
                    .writePolicy(AitheronMemoryConfig.WritePolicy.OFF)
                    .build())
                .build());
            assertThrows(
                AitherException.class,
                () -> readOnly.remember("must be refused"));

            // Without memory declared, remember fails and the snapshot
            // omits the optional compaction and memory configuration.
            Aitheron plain = runtime.createAitheron(AitheronConfig.builder()
                .name("plain-agent")
                .instructions("instructions")
                .build());
            assertThrows(
                AitherException.class,
                () -> plain.remember("must be refused"));
            Map<String, Object> plainSnapshot = plain.contextUsageSnapshot();
            assertTrue(!plainSnapshot.containsKey("compaction"));
            assertTrue(!plainSnapshot.containsKey("memory"));
            assertTrue(plainSnapshot.containsKey("compaction_stats"));
            assertTrue(plainSnapshot.containsKey("memory_stats"));
            assertEquals(List.of(), plainSnapshot.get("context_events"));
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
