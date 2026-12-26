package io.aither.sdk.chat;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** Typed content part surface: factories, wire maps, and text access. */
final class ChatContentTest {

    @Test
    void imagePartWireMap() {
        ContentPart part = ContentPart.imageData("image/png", "aGVsbG8=");
        assertEquals(
            Map.of(
                "type", "image",
                "media_type", "image/png",
                "data", "aGVsbG8="),
            part.toMap());
    }

    @Test
    void reasoningPartRoundTripsThroughWireMap() {
        ContentPart part = ContentPart.fromMap(Map.of(
            "type", "reasoning",
            "text", "looking",
            "provider", "anthropic",
            "provider_state", Map.of("signature", "sig")));
        assertEquals(ContentPart.Type.REASONING, part.type());
        assertEquals("looking", part.text());
        assertEquals("anthropic", part.provider());
        assertEquals(Map.of("signature", "sig"), part.providerState());
        assertNull(part.data());
    }

    @Test
    void textContentExcludesReasoning() {
        ChatMessage message = ChatMessage.assistantParts(List.of(
            ContentPart.reasoning("looking", "fake", null),
            ContentPart.text("a cat")));
        assertEquals("a cat", message.textContent());
        assertEquals(2, message.parts().size());
    }

    @Test
    void plainTextStaysOneTextPart() {
        ChatMessage message = ChatMessage.user("hello");
        assertEquals("hello", message.textContent());
        assertEquals(
            List.of(ContentPart.text("hello")), message.parts());
    }

    @Test
    void responsePartsFromWireMaps() {
        ChatMessage message = new ChatMessage(ChatMessage.Role.ASSISTANT, List.of(
            Map.of(
                "type", "reasoning",
                "text", "looking",
                "provider", "fake"),
            Map.of("type", "text", "text", "a cat")));
        assertEquals("a cat", message.textContent());
        assertEquals(ContentPart.Type.REASONING, message.parts().get(0).type());
    }
}
