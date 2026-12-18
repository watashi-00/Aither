package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class AitheronConfigPolicyTest {

    @Test
    void acceptsProviderAndProviderOptions() {
        AitheronConfig config = AitheronConfig.builder()
            .name("agent-a")
            .instructions("instructions")
            .provider("custom-provider")
            .providerOptions(Map.of("temperature", 0.5))
            .tools(List.of("tool-a", "tool-b"))
            .build();
        assertEquals("agent-a", config.name());
        assertEquals("custom-provider", config.provider());
        assertEquals(0.5, config.providerOptions().get("temperature"));
        assertEquals(List.of("tool-a", "tool-b"), config.tools());
    }

    @Test
    void rejectsBlankProvider() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder().name("a").instructions("i").provider("  ").build()
        );
    }

    @Test
    void rejectsBlankToolName() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder()
                .name("a")
                .instructions("i")
                .tools(List.of("valid", "  "))
                .build()
        );
    }

    @Test
    void acceptsNullProviderAndTools() {
        AitheronConfig config = AitheronConfig.builder().name("a").instructions("i").build();
        assertNull(config.provider());
        assertNull(config.providerOptions());
        assertNull(config.tools());
    }

    @Test
    void acceptsDefaultTwoArgConstructor() {
        AitheronConfig config = new AitheronConfig("a", "i");
        assertNull(config.provider());
        assertNull(config.providerOptions());
        assertNull(config.tools());
        assertNull(config.contextBudget());
        assertNull(config.tokenCounter());
        assertNull(config.compaction());
        assertNull(config.memory());
        assertEquals("a", config.name());
        assertEquals("i", config.instructions());
    }

    @Test
    void acceptsPositiveContextBudget() {
        AitheronConfig config = AitheronConfig.builder()
            .name("a")
            .instructions("i")
            .contextBudget(10)
            .build();
        assertEquals(Integer.valueOf(10), config.contextBudget());
    }

    @Test
    void rejectsZeroContextBudget() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder().name("a").instructions("i").contextBudget(0).build()
        );
    }

    @Test
    void rejectsNegativeContextBudget() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder().name("a").instructions("i").contextBudget(-5).build()
        );
    }

    @Test
    void acceptsNamedTokenCounter() {
        AitheronConfig config = AitheronConfig.builder()
            .name("a")
            .instructions("i")
            .tokenCounter(TokenCounter.named("model-tokenizer"))
            .build();
        assertEquals("model-tokenizer", config.tokenCounter().name());
        assertNull(config.tokenCounter().bytesPerToken());
    }

    @Test
    void acceptsBytesPerTokenCounter() {
        AitheronConfig config = AitheronConfig.builder()
            .name("a")
            .instructions("i")
            .tokenCounter(TokenCounter.bytesPerToken(3.0))
            .build();
        assertNull(config.tokenCounter().name());
        assertEquals(3.0, config.tokenCounter().bytesPerToken());
    }

    @Test
    void rejectsInvalidTokenCounters() {
        assertThrows(
            IllegalArgumentException.class,
            () -> TokenCounter.named("  ")
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> TokenCounter.bytesPerToken(0)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> TokenCounter.bytesPerToken(Double.NaN)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> new TokenCounter("named", 3.0)
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> new TokenCounter(null, null)
        );
    }

    @Test
    void acceptsCompactionAndMemoryPolicies() {
        AitheronConfig config = AitheronConfig.builder()
            .name("a")
            .instructions("i")
            .sessionId("user-42")
            .contextBudget(32000)
            .compaction(AitheronCompactionConfig.builder()
                .summarization(
                    AitheronCompactionConfig.Summarization.DETERMINISTIC)
                .keepRecentTurns(2)
                .build())
            .memory(AitheronMemoryConfig.builder()
                .writePolicy(AitheronMemoryConfig.WritePolicy.EXPLICIT)
                .retrieveLimit(3)
                .build())
            .build();
        assertNull(config.compaction().enabled());
        assertEquals(
            AitheronCompactionConfig.Summarization.DETERMINISTIC,
            config.compaction().summarization());
        assertEquals(Integer.valueOf(2), config.compaction().keepRecentTurns());
        assertNull(config.memory().enabled());
        assertEquals(
            AitheronMemoryConfig.WritePolicy.EXPLICIT,
            config.memory().writePolicy());
        assertEquals(Integer.valueOf(3), config.memory().retrieveLimit());
        assertEquals(
            "deterministic",
            AitheronCompactionConfig.Summarization.DETERMINISTIC.wireName());
        assertEquals(
            AitheronCompactionConfig.Summarization.OFF,
            AitheronCompactionConfig.Summarization.fromWireName("off"));
        assertEquals(
            AitheronMemoryConfig.WritePolicy.OFF,
            AitheronMemoryConfig.WritePolicy.fromWireName("off"));
    }

    @Test
    void rejectsInvalidCompactionAndMemoryPolicies() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronCompactionConfig.builder().keepRecentTurns(-1).build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronMemoryConfig.builder().retrieveLimit(0).build()
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronCompactionConfig.Summarization.fromWireName("magic")
        );
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronMemoryConfig.WritePolicy.fromWireName("silent")
        );
        // Declaring compaction enables it, so a budget is required.
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder()
                .name("a")
                .instructions("i")
                .compaction(AitheronCompactionConfig.builder().build())
                .build()
        );
        // Declaring memory enables it, so a session id is required.
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder()
                .name("a")
                .instructions("i")
                .memory(AitheronMemoryConfig.builder().build())
                .build()
        );
    }

    @Test
    void acceptsDisabledCompactionAndMemoryWithoutPrerequisites() {
        AitheronConfig config = AitheronConfig.builder()
            .name("a")
            .instructions("i")
            .compaction(AitheronCompactionConfig.builder()
                .enabled(false)
                .build())
            .memory(AitheronMemoryConfig.builder()
                .enabled(false)
                .build())
            .build();
        assertEquals(Boolean.FALSE, config.compaction().enabled());
        assertEquals(Boolean.FALSE, config.memory().enabled());
    }

    @Test
    void rejectsDuplicateToolNames() {
        assertThrows(
            IllegalArgumentException.class,
            () -> AitheronConfig.builder()
                .name("a")
                .instructions("i")
                .tools(List.of("tool-a", "tool-a"))
                .build()
        );
    }

    @Test
    void passesConfigurationToRuntime() {
        AitheronConfig config = AitheronConfig.builder()
            .name("agent-with-policy")
            .instructions("be helpful")
            .provider("named-provider")
            .providerOptions(Map.of("key", "value"))
            .tools(List.of("allowed_tool"))
            .build();
        assertNotNull(config.provider());
        assertEquals("named-provider", config.provider());
        assertEquals("value", config.providerOptions().get("key"));
        assertEquals(List.of("allowed_tool"), config.tools());
    }
}
