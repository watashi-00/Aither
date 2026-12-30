package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class AgentRunOptionsTest {
    @Test
    void throwingObserverIsIsolatedFromTheRun() {
        AgentRunOptions options = AgentRunOptions.builder()
            .onEvent(event -> {
                throw new IllegalStateException("observer boom");
            })
            .build();
        AgentEvent terminal = new AgentEvent(
            AgentEvent.Type.COMPLETED, 1, null, null, 0, null, null, null, null, null,
            List.of(), null, null);
        assertDoesNotThrow(() -> options.notifyEvent(terminal));
    }

    @Test
    void chatOptionsCannotCarryAgentPolicyKeys() {
        IllegalArgumentException error = assertThrows(
            IllegalArgumentException.class,
            () -> AgentRunOptions.builder()
                .chatOptions(Map.of("max_steps", 99)));
        assertTrue(error.getMessage().contains("agent run option"));
    }
}
