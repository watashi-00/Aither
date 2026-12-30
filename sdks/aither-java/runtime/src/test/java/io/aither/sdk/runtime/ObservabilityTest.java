package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.testing.FakeProvider;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class ObservabilityTest {

    @Test
    void listenerReceivesProviderEventWithUsageAndCost() {
        List<ObservabilityEvent> received = new ArrayList<>();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(FakeProvider.chat(List.of(Map.of(
                "content", "ok",
                "usage", Map.of(
                    "prompt_tokens", 1000,
                    "completion_tokens", 500,
                    "total_tokens", 1500)
            )), "fake-model"))
            .observability(ObservabilityConfig.builder()
                .prices("USD", List.of(ObservabilityConfig.ModelPrice.of(
                    "fake", "fake-model", 2000, 4000)))
                .build())
            .build()
            .start()) {
            Runnable unsubscribe = runtime.onEvent(event -> {
                received.add(event);
                throw new IllegalStateException(
                    "listener failure must not fail chat");
            });
            ChatResponse response = runtime.chat(
                List.of(ChatMessage.user("secret prompt")));
            assertEquals("ok", response.message().content());
            assertEquals(1, received.size());
            ObservabilityEvent event = received.get(0);
            assertEquals("provider", event.type());
            assertEquals("chat", event.operation());
            assertEquals("fake", event.provider());
            assertEquals("fake-model", event.model());
            assertEquals(ObservabilityEvent.Outcome.SUCCESS, event.outcome());
            assertNotNull(event.traceId());
            assertNotNull(event.usage());
            assertEquals(1500L, event.usage().totalTokens().longValue());
            assertNotNull(event.cost());
            assertEquals(4.0, event.cost().amount());
            assertEquals("USD", event.cost().currency());
            assertNull(event.payload());

            Map<String, Object> snapshot = runtime.usageSnapshot();
            Map<?, ?> totals = (Map<?, ?>) snapshot.get("totals");
            assertEquals(1500L,
                ((Number) totals.get("total_tokens")).longValue());
            Map<?, ?> cost = (Map<?, ?>) totals.get("cost");
            assertEquals(4.0, ((Number) cost.get("amount")).doubleValue());

            unsubscribe.run();
            assertTrue(runtime.pollObservabilityEvents().events().isEmpty());
        }
    }

    @Test
    void pollWithoutPricesHasNoCost() {
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(FakeProvider.chat(List.of(Map.of(
                "content", "ok",
                "usage", Map.of(
                    "prompt_tokens", 10,
                    "completion_tokens", 5,
                    "total_tokens", 15)
            )), "fake-model"))
            .build()
            .start()) {
            runtime.chat(List.of(ChatMessage.user("hi")));
            ObservabilityEventBatch batch = runtime.pollObservabilityEvents();
            assertEquals(1, batch.events().size());
            assertEquals(0, batch.dropped());
            assertNull(batch.events().get(0).cost());
            Map<?, ?> totals = (Map<?, ?>) runtime.usageSnapshot().get("totals");
            assertFalse(totals.containsKey("cost"));
        }
    }

    @Test
    void configRejectsInvalidPrices() {
        assertThrows(IllegalArgumentException.class, () ->
            ObservabilityConfig.ModelPrice.of("fake-model", -1, 0));
        assertThrows(IllegalArgumentException.class, () ->
            ObservabilityConfig.builder()
                .prices("USD", List.of(
                    ObservabilityConfig.ModelPrice.of("fake-model", 1, 1),
                    ObservabilityConfig.ModelPrice.of("fake-model", 2, 2)))
                .build());
        assertThrows(IllegalArgumentException.class, () ->
            ObservabilityConfig.builder().maxEvents(65_537).build());
    }
}
