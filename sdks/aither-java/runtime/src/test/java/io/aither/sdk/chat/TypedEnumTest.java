package io.aither.sdk.chat;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.aither.sdk.runtime.AgentEvent;
import io.aither.sdk.runtime.AgentStopReason;
import io.aither.sdk.runtime.ObservabilityEvent;
import org.junit.jupiter.api.Test;

/**
 * Closed-set wire values are the record components themselves, not a
 * String beside an enum. Runtime-produced sets that can grow degrade
 * to an UNKNOWN constant instead of throwing.
 */
final class TypedEnumTest {

    @Test
    void chatMessageRoleRoundTrips() {
        ChatMessage message = new ChatMessage(ChatMessage.Role.USER, "hello");
        assertEquals(ChatMessage.Role.USER, message.role());
        assertEquals("user", message.role().wireName());
        assertEquals(
            ChatMessage.Role.ASSISTANT, ChatMessage.assistant("hi").role());
        assertEquals(ChatMessage.Role.TOOL, ChatMessage.Role.fromWireName("tool"));
    }

    @Test
    void contentPartTypeRoundTrips() {
        assertEquals(ContentPart.Type.TEXT, ContentPart.text("hi").type());
        assertEquals(
            ContentPart.Type.IMAGE,
            ContentPart.imageUrl("https://example.invalid/i.png").type());
        assertEquals(
            ContentPart.Type.REASONING,
            ContentPart.Type.fromWireName("reasoning"));
    }

    @Test
    void streamEventTypeRoundTrips() {
        ChatStreamEvent event = new ChatStreamEvent(
            ChatStreamEvent.Type.REASONING_DELTA, "x", null);
        assertEquals(ChatStreamEvent.Type.REASONING_DELTA, event.type());
        assertEquals("completed", ChatStreamEvent.Type.COMPLETED.wireName());
        assertEquals(
            ChatStreamEvent.Type.TOOL_CALL_FINISHED,
            ChatStreamEvent.Type.fromWireName("tool_call_finished"));
    }

    @Test
    void agentEventTypeRoundTrips() {
        AgentEvent event = new AgentEvent(
            AgentEvent.Type.APPROVAL_REQUESTED, 1, null, null, 0, null,
            null, null, null, null, null, null, null);
        assertEquals(AgentEvent.Type.APPROVAL_REQUESTED, event.type());
        assertEquals(
            AgentEvent.Type.STOPPED, AgentEvent.Type.fromWireName("stopped"));
    }

    @Test
    void unknownCallerWireValuesThrow() {
        assertThrows(
            IllegalArgumentException.class,
            () -> ChatMessage.Role.fromWireName("developer"));
        assertThrows(
            IllegalArgumentException.class,
            () -> AgentEvent.Type.fromWireName("exploded"));
    }

    @Test
    void unknownRuntimeWireValuesDegradeToUnknown() {
        assertEquals(
            AgentStopReason.UNKNOWN,
            AgentStopReason.fromWireName("exploded"));
        assertEquals(
            ObservabilityEvent.Outcome.UNKNOWN,
            ObservabilityEvent.Outcome.fromWireName("exploded"));
    }
}
