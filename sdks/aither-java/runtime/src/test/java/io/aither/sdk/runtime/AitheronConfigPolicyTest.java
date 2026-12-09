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
        assertEquals("a", config.name());
        assertEquals("i", config.instructions());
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
