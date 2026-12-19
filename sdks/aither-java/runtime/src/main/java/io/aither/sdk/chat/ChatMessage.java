package io.aither.sdk.chat;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * A role and content pair in a chat conversation.
 *
 * <p>Content is plain text, a {@code List<ContentPart>} of typed
 * provider-neutral parts (text, image, audio, reasoning), or structured
 * tool-result data. Text-only responses keep plain string content;
 * responses carrying reasoning keep the typed part list.</p>
 *
 * @param role conversation role, such as {@code system}, {@code user}, or {@code assistant}
 * @param content text, typed content parts, or structured tool content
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

    /** Creates a user message from typed content parts. */
    public static ChatMessage userParts(List<ContentPart> parts) {
        return new ChatMessage(
            "user", List.copyOf(Objects.requireNonNull(parts, "parts")));
    }

    /** Creates an assistant message. */
    public static ChatMessage assistant(String content) {
        return new ChatMessage("assistant", content);
    }

    /** Creates an assistant message from typed content parts. */
    public static ChatMessage assistantParts(List<ContentPart> parts) {
        return new ChatMessage(
            "assistant", List.copyOf(Objects.requireNonNull(parts, "parts")));
    }

    /** Creates a tool message. */
    public static ChatMessage tool(String content) {
        return new ChatMessage("tool", content);
    }

    /**
     * Typed content parts of this message. Plain text becomes one text
     * part; structured tool content yields an empty list.
     */
    public List<ContentPart> parts() {
        if (content instanceof String text) {
            return List.of(ContentPart.text(text));
        }
        if (content instanceof List<?> list) {
            List<ContentPart> parts = new ArrayList<>(list.size());
            for (Object entry : list) {
                if (entry instanceof ContentPart part) {
                    parts.add(part);
                } else if (entry instanceof Map<?, ?> map) {
                    parts.add(ContentPart.fromMap(map));
                } else {
                    throw new IllegalStateException(
                        "Chat message content contains an invalid part");
                }
            }
            return List.copyOf(parts);
        }
        return List.of();
    }

    /** User-visible text, excluding reasoning and media parts. */
    public String textContent() {
        if (content instanceof String text) {
            return text;
        }
        StringBuilder builder = new StringBuilder();
        for (ContentPart part : parts()) {
            if ("text".equals(part.type()) && part.text() != null) {
                builder.append(part.text());
            }
        }
        return builder.toString();
    }
}
