package io.aither.sdk.testing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.AitherTool;
import io.aither.sdk.runtime.ChatStream;
import io.aither.sdk.runtime.ProviderResilience;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class FakeProviderTest {

    @Test
    void buildsDeterministicProviderConfiguration() {
        ChatProviderConfig configuration = FakeProvider.chat(List.of(
            FakeProvider.respond("hello")));
        assertEquals("fake", configuration.provider());
        assertEquals(
            List.of(Map.of("content", "hello")),
            configuration.options().get("script"));

        assertThrows(
            IllegalArgumentException.class,
            () -> FakeProvider.chat(List.of()));
    }

    @Test
    void runsAgentLoopWithHostToolAndZeroNetwork() {
        AitherTool tool = AitherTool.builder("get_time")
            .description("Get a time")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("zone", Map.of("type", "string")),
                "required", List.of("zone")
            ))
            .handler(arguments -> {
                assertEquals("UTC", arguments.get("zone"));
                return "12:00 UTC";
            })
            .build();

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(FakeProvider.chat(List.of(
                FakeProvider.toolCall("get_time", Map.of("zone", "UTC")),
                FakeProvider.respond("the time is 12:00 UTC"))))
            .tool(tool)
            .build()
            .start()) {
            ChatResponse response = runtime.chat(
                List.of(ChatMessage.user("what time is it?")));
            assertEquals("the time is 12:00 UTC", response.message().content());
            assertEquals("fake-model", response.model());
        }
    }

    @Test
    void replaysRecordedConversationByteIdentically() {
        Path fixture = fixturePath();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(FakeProvider.replay(fixture))
            .build()
            .start()) {
            List<String> deltas = new ArrayList<>();
            ChatResponse completed = null;
            try (ChatStream stream = runtime.chatStream(
                    List.of(ChatMessage.user("Hello")))) {
                while (stream.hasNext()) {
                    ChatStreamEvent event = stream.next();
                    if (event.type() == ChatStreamEvent.Type.DELTA) {
                        deltas.add(event.content());
                    } else {
                        completed = event.response();
                    }
                }
            }
            assertEquals(List.of("Hello", ", how can I help?"), deltas);
            assertNotNull(completed);
            assertEquals("Hello, how can I help?", completed.message().content());
            assertEquals("recorded-model", completed.model());
            assertEquals("stop", completed.finishReason());
            assertNotNull(completed.usage());
            assertEquals(11L, completed.usage().totalTokens());

            ChatResponse response = runtime.chat(List.of(
                ChatMessage.user("Hello"),
                ChatMessage.assistant("Hello, how can I help?"),
                ChatMessage.user("When does my order ship?")));
            assertEquals("Your order ships tomorrow.", response.message().content());
            assertEquals(26L, response.usage().totalTokens());
        }
    }

    @Test
    void recordWrapsAnExistingConfiguration() {
        ChatProviderConfig recorded = FakeProvider.record(
            ChatProviderConfig.builder("ollama").model("llama3.2").build(),
            Path.of("conversation.json"));
        assertEquals("ollama", recorded.provider());
        assertEquals("llama3.2", recorded.options().get("model"));
        assertTrue(recorded.options().containsKey("record"));
    }

    @Test
    void providerResilienceRetriesThenFallsBackInConfiguredOrder() {
        ChatProviderConfig primary = ChatProviderConfig.builder("fake")
            .model("primary-fake")
            .option("script", List.of(
                FakeProvider.error("primary unavailable", 503, true),
                FakeProvider.error("primary unavailable", 503, true)))
            .resilience(ProviderResilience.builder()
                .retry(new ProviderResilience.Retry(2, 0.01, 0.01, 0))
                .build())
            .fallback(FakeProvider.chat(
                List.of(FakeProvider.respond("fallback answer")),
                "fallback-fake"))
            .build();

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(primary)
            .build()
            .start()) {
            ChatResponse response = runtime.chat(
                List.of(ChatMessage.user("hello")));
            assertEquals("fallback answer", response.message().content());
            assertEquals("fallback-fake", response.model());
        }
    }

    private static Path fixturePath() {
        Path directory = Path.of("").toAbsolutePath();
        while (directory != null) {
            Path candidate = directory.resolve(
                Path.of("tests", "fixtures", "recorded", "support-chat.json"));
            if (Files.isRegularFile(candidate)) {
                return candidate;
            }
            directory = directory.getParent();
        }
        throw new IllegalStateException("Could not locate recorded fixture");
    }
}
