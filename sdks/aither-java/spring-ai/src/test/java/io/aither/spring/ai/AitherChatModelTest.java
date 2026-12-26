package io.aither.spring.ai;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.chat.ChatUsage;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.NoSuchElementException;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Test;
import org.springframework.ai.chat.messages.AssistantMessage;
import org.springframework.ai.chat.messages.SystemMessage;
import org.springframework.ai.chat.messages.ToolResponseMessage;
import org.springframework.ai.chat.messages.UserMessage;
import org.springframework.ai.chat.model.ChatResponse;
import org.springframework.ai.chat.prompt.Prompt;
import org.springframework.ai.retry.NonTransientAiException;
import reactor.test.StepVerifier;

final class AitherChatModelTest {
    @Test
    void mapsTextMessagesOptionsAndResponseMetadata() {
        FakeBackend backend = new FakeBackend();
        AitherChatModel model = new AitherChatModel(
            backend,
            "configured-model",
            Map.of("temperature", 0.2, "model", "configured-model")
        );
        AitherChatOptions requestOptions = AitherChatOptions.builder()
            .model("configured-model")
            .temperature(0.4)
            .option("repeat_penalty", 1.1)
            .build();

        ChatResponse response = model.call(new Prompt(
            List.of(new SystemMessage("rules"), new UserMessage("hello")),
            requestOptions
        ));

        assertEquals(
            List.of(ChatMessage.system("rules"), ChatMessage.user("hello")),
            backend.messages
        );
        assertEquals(0.4, backend.options.get("temperature"));
        assertEquals(1.1, backend.options.get("repeat_penalty"));
        assertEquals("answer", response.getResult().getOutput().getText());
        assertEquals("model-from-runtime", response.getMetadata().getModel());
        assertEquals("stop", response.getResult().getMetadata().getFinishReason());
        assertEquals(3, response.getMetadata().getUsage().getPromptTokens());
        assertEquals(4, response.getMetadata().getUsage().getCompletionTokens());
        assertEquals(7, response.getMetadata().getUsage().getTotalTokens());
        assertEquals(0.2, model.getOptions().getTemperature());
    }

    @Test
    void mapsToolResponsesAndRejectsToolCalls() {
        FakeBackend backend = new FakeBackend();
        AitherChatModel model = new AitherChatModel(backend, "model", Map.of());
        ToolResponseMessage toolResponse = ToolResponseMessage.builder()
            .responses(List.of(new ToolResponseMessage.ToolResponse(
                "call-id",
                "lookup",
                "tool result"
            )))
            .build();

        model.call(new Prompt(toolResponse));
        assertEquals(List.of(ChatMessage.tool("tool result")), backend.messages);

        AssistantMessage toolCall = AssistantMessage.builder()
            .toolCalls(List.of(new AssistantMessage.ToolCall(
                "call-id",
                "function",
                "lookup",
                "{}"
            )))
            .build();
        assertThrows(UnsupportedOperationException.class, () ->
            model.call(new Prompt(toolCall))
        );
    }

    @Test
    void streamsDeltasAndFinalMetadataAndClosesTheEventStream() {
        FakeEventStream stream = new FakeEventStream(List.of(
            new ChatStreamEvent(ChatStreamEvent.Type.DELTA, "part", null),
            new ChatStreamEvent(ChatStreamEvent.Type.COMPLETED, null, response())
        ));
        FakeBackend backend = new FakeBackend();
        backend.stream = stream;
        AitherChatModel model = new AitherChatModel(backend, "model", Map.of());

        StepVerifier.create(model.stream(new Prompt("question")))
            .assertNext(chunk -> assertEquals("part", chunk.getResult().getOutput().getText()))
            .assertNext(chunk -> {
                assertEquals("", chunk.getResult().getOutput().getText());
                assertEquals("model-from-runtime", chunk.getMetadata().getModel());
                assertEquals("stop", chunk.getResult().getMetadata().getFinishReason());
            })
            .verifyComplete();

        assertTrue(stream.closed);
    }

    @Test
    void cancellationClosesTheEventStreamAndBackendErrorsAreNonTransient() {
        FakeEventStream stream = new FakeEventStream(List.of(
            new ChatStreamEvent(ChatStreamEvent.Type.DELTA, "first", null),
            new ChatStreamEvent(ChatStreamEvent.Type.DELTA, "second", null)
        ));
        FakeBackend backend = new FakeBackend();
        backend.stream = stream;
        AitherChatModel model = new AitherChatModel(backend, "model", Map.of());

        StepVerifier.create(model.stream(new Prompt("question")), 1)
            .expectNextMatches(chunk -> chunk.getResult().getOutput().getText().equals("first"))
            .thenCancel()
            .verify();
        assertTrue(stream.closed);

        FakeEventStream failedStream = new FakeEventStream(List.of());
        failedStream.failure = new IllegalStateException("read failed");
        backend.stream = failedStream;
        StepVerifier.create(model.stream(new Prompt("question")))
            .expectError(NonTransientAiException.class)
            .verify();
        assertTrue(failedStream.closed);
    }

    @Test
    void mapsServiceStatusRetryClassification() {
        assertTrue(AitherModelErrors.mapServiceStatus(408, new IllegalStateException())
            instanceof org.springframework.ai.retry.TransientAiException);
        assertTrue(AitherModelErrors.mapServiceStatus(429, new IllegalStateException())
            instanceof org.springframework.ai.retry.TransientAiException);
        assertTrue(AitherModelErrors.mapServiceStatus(502, new IllegalStateException())
            instanceof org.springframework.ai.retry.TransientAiException);
        assertTrue(AitherModelErrors.mapServiceStatus(503, new IllegalStateException())
            instanceof org.springframework.ai.retry.TransientAiException);
        assertTrue(AitherModelErrors.mapServiceStatus(500, new IllegalStateException())
            instanceof NonTransientAiException);
        assertFalse(AitherModelErrors.mapServiceStatus(401, new IllegalStateException())
            instanceof org.springframework.ai.retry.TransientAiException);
    }

    private static io.aither.sdk.chat.ChatResponse response() {
        return new io.aither.sdk.chat.ChatResponse(
            ChatMessage.assistant("answer"),
            "model-from-runtime",
            "stop",
            new ChatUsage(3L, 4L, 7L),
            null
        );
    }

    private static final class FakeBackend implements AitherChatBackend {
        private List<ChatMessage> messages;
        private Map<String, Object> options;
        private ChatEventStream stream;

        @Override
        public io.aither.sdk.chat.ChatResponse chat(
            List<ChatMessage> messages,
            Map<String, Object> options
        ) {
            this.messages = messages;
            this.options = options;
            return response();
        }

        @Override
        public ChatEventStream stream(
            List<ChatMessage> messages,
            Map<String, Object> options
        ) {
            this.messages = messages;
            this.options = options;
            return stream;
        }
    }

    private static final class FakeEventStream implements ChatEventStream {
        private final Iterator<ChatStreamEvent> events;
        private final AtomicInteger readCount = new AtomicInteger();
        private boolean closed;
        private RuntimeException failure;

        private FakeEventStream(List<ChatStreamEvent> events) {
            this.events = events.iterator();
        }

        @Override
        public boolean hasNext() {
            if (failure != null && readCount.getAndIncrement() == 0) {
                throw failure;
            }
            return events.hasNext();
        }

        @Override
        public ChatStreamEvent next() {
            if (!events.hasNext()) {
                throw new NoSuchElementException();
            }
            return events.next();
        }

        @Override
        public Iterator<ChatStreamEvent> iterator() {
            return this;
        }

        @Override
        public void close() {
            closed = true;
        }
    }
}
