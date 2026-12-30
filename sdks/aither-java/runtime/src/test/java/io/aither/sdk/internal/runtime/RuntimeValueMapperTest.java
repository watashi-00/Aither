package io.aither.sdk.internal.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AgentRunResult;
import io.aither.sdk.runtime.AgentStopReason;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** Unit coverage for native chat response mapping, including structured output. */
final class RuntimeValueMapperTest {

    private static Map<String, Object> nativeChatResponse(Object parsed) {
        Map<String, Object> response = new LinkedHashMap<>();
        response.put("message", Map.of(
            "role", "assistant",
            "content", "{\"answer\":\"hi\",\"confidence\":0.9}"
        ));
        response.put("model", "test-model");
        response.put("finish_reason", "stop");
        response.put("usage", Map.of(
            "prompt_tokens", 5,
            "completion_tokens", 10,
            "total_tokens", 15
        ));
        if (parsed != null) {
            response.put("parsed", parsed);
        }
        return response;
    }

    @Test
    void mapsEmptyNativeResultLists() {
        // An empty Lua table crosses the native boundary as an empty map.
        assertEquals(
            List.of(),
            RuntimeValueMapper.readVectorSearchResults(Map.of())
        );
        assertEquals(List.of(), RuntimeValueMapper.readEmbeddings(Map.of()));
        assertThrows(
            AitherException.class,
            () -> RuntimeValueMapper.readVectorSearchResults(
                Map.of("document", Map.of())
            )
        );
    }

    @Test
    void mapsToolLifecycleStreamEvents() {
        for (String type : List.of("tool_call_started", "tool_call_finished")) {
            ChatStreamEvent event = RuntimeValueMapper.readChatStreamEvent(
                Map.of("type", type, "id", "call-1", "name", "get_weather")
            );
            assertEquals(type, event.type().wireName());
            assertNull(event.content());
            assertNull(event.response());
        }
    }

    @Test
    void mapsWhitespaceOnlyStreamDelta() {
        ChatStreamEvent event = RuntimeValueMapper.readChatStreamEvent(
            Map.of("type", "delta", "content", "\n\n")
        );

        assertEquals(ChatStreamEvent.Type.DELTA, event.type());
        assertEquals("\n\n", event.content());
        assertNull(event.response());
    }

    @Test
    void mapsReasoningStreamDelta() {
        ChatStreamEvent event = RuntimeValueMapper.readChatStreamEvent(
            Map.of("type", "reasoning_delta", "content", "looking")
        );

        assertEquals(ChatStreamEvent.Type.REASONING_DELTA, event.type());
        assertEquals("looking", event.content());
        assertNull(event.response());
    }

    @Test
    void mapsParsedStructuredOutputFromNativeResponse() {
        Map<String, Object> parsed = Map.of("answer", "hi", "confidence", 0.9);

        ChatResponse response = RuntimeValueMapper.readChatResponse(
            nativeChatResponse(parsed)
        );

        assertEquals(ChatMessage.Role.ASSISTANT, response.message().role());
        assertEquals("test-model", response.model());
        assertEquals("stop", response.finishReason());
        assertEquals(parsed, response.parsed());
    }

    @Test
    void parsedIsNullWhenRuntimeOmitsIt() {
        ChatResponse response = RuntimeValueMapper.readChatResponse(
            nativeChatResponse(null)
        );

        assertNull(response.parsed());
    }

    @Test
    void mapsParsedArrayAndScalarValues() {
        List<Object> array = List.of("a", "b");
        ChatResponse arrayResponse = RuntimeValueMapper.readChatResponse(
            nativeChatResponse(array)
        );
        assertEquals(array, arrayResponse.parsed());

        ChatResponse scalarResponse = RuntimeValueMapper.readChatResponse(
            nativeChatResponse("plain text")
        );
        assertEquals("plain text", scalarResponse.parsed());
    }

    @Test
    void completedStreamEventCarriesParsedResponse() {
        Map<String, Object> parsed = Map.of("answer", "hi");
        Map<String, Object> event = new LinkedHashMap<>();
        event.put("type", "completed");
        event.put("response", nativeChatResponse(parsed));

        ChatStreamEvent streamEvent = RuntimeValueMapper.readChatStreamEvent(event);

        assertEquals(ChatStreamEvent.Type.COMPLETED, streamEvent.type());
        assertEquals(parsed, streamEvent.response().parsed());
    }

    @Test
    void mapsCancelledAgentRunResult() {
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("stop_reason", "cancelled");
        result.put("steps", 1);
        result.put("tool_calls", 0);
        result.put("error", Map.of(
            "code", "cancelled",
            "message", "Agent run was cancelled"
        ));

        AgentRunResult mapped = RuntimeValueMapper.readAgentRunResult(result);

        assertEquals(AgentStopReason.CANCELLED, mapped.stopReason());
        assertEquals("cancelled", mapped.stopReason().wireName());
        assertEquals(AitherErrorCode.CANCELLED, mapped.error().code());
        assertEquals("cancelled", mapped.error().rawCode());
        assertNull(mapped.response());
    }

    @Test
    void rejectsMissingModel() {
        Map<String, Object> response = nativeChatResponse(null);
        response.remove("model");

        assertThrows(
            AitherException.class,
            () -> RuntimeValueMapper.readChatResponse(response)
        );
    }
}