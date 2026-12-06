package io.aither.sdk;

import java.util.Map;
import java.util.Objects;

/**
 * A role and content pair in a chat conversation.
 *
 * @param role conversation role, such as {@code system}, {@code user}, or {@code assistant}
 * @param content text or provider-specific content
 */
public record ChatMessage(String role, Object content) {
    public ChatMessage {
        Objects.requireNonNull(role, "role");
        Objects.requireNonNull(content, "content");
    }

    /** Creates a system message. */
    public static ChatMessage system(String content) {
        return new ChatMessage("system", content);
    }

    /** Creates a user message. */
    public static ChatMessage user(String content) {
        return new ChatMessage("user", content);
    }

    /** Creates an assistant message. */
    public static ChatMessage assistant(String content) {
        return new ChatMessage("assistant", content);
    }

    /** Creates a tool message. */
    public static ChatMessage tool(String content) {
        return new ChatMessage("tool", content);
    }

    Map<String, Object> toMap() {
        return Map.of("role", role, "content", content);
    }
}
