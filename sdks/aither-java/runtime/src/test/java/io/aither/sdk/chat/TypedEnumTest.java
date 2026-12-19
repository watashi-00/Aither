package io.aither.sdk.chat;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.aither.sdk.runtime.AgentEvent;
import org.junit.jupiter.api.Test;

/**
 * Closed-set wire values exposed as enums beside the String record
 * components, which stay for compatibility.
 */
final class TypedEnumTest {

    @Test
    void chatMessageRoleRoundTrips() {
        ChatMessage message = new ChatMessage(ChatMessage.Role.USER, "hello");
        assertEquals("user", message.role());
        assertEquals(ChatMessage.Role.USER, message.typedRole());
        assertEquals(
            ChatMessage.Role.ASSISTANT, ChatMessage.assistant("hi").typedRole());
        assertEquals(ChatMessage.Role.TOOL, ChatMessage.Role.fromWireName("tool"));
    }

    @Test
    void contentPartTypeRoundTrips() {
        assertEquals(ContentPart.Type.TEXT, ContentPart.text("hi").typedType());
        assertEquals(
            ContentPart.Type.IMAGE,
            ContentPart.imageUrl("https://example.invalid/i.png").typedType());
        assertEquals(
            ContentPart.Type.REASONING,
            ContentPart.Type.fromWireName("reasoning"));
    }

    @Test
    void streamEventTypeRoundTrips() {
        ChatStreamEvent event = new ChatStreamEvent("reasoning_delta", "x", null);
        assertEquals(ChatStreamEvent.Type.REASONING_DELTA, event.typedType());
        assertEquals("completed", ChatStreamEvent.Type.COMPLETED.wireName());
    }

    @Test
    void agentEventTypeRoundTrips() {
        AgentEvent event = new AgentEvent(
            "approval_requested", 1, null, null, 0, null, null, null, null,
            null, null, null, null);
        assertEquals(AgentEvent.Type.APPROVAL_REQUESTED, event.typedType());
        assertEquals(
            AgentEvent.Type.STOPPED, AgentEvent.Type.fromWireName("stopped"));
    }

    @Test
    void unknownWireValuesStayVerbatimAndThrowTyped() {
        ChatMessage custom = new ChatMessage("developer", "hello");
        assertEquals("developer", custom.role());
        assertThrows(IllegalArgumentException.class, custom::typedRole);
        assertThrows(
            IllegalArgumentException.class,
            () -> AgentEvent.Type.fromWireName("exploded"));
    }
}
