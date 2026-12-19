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

    /** Conversation role of a chat message. */
    public enum Role {
        /** System instructions. */
        SYSTEM("system"),
        /** User input. */
        USER("user"),
        /** Assistant output. */
        ASSISTANT("assistant"),
        /** Tool result. */
        TOOL("tool");

        private final String wireName;

        Role(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code system}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code system}. */
        public static Role fromWireName(String wireName) {
            for (Role value : values()) {
                if (value.wireName.equals(wireName)) {
                    return value;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported chat message role: " + wireName);
        }
    }

    /** Creates a message with a typed role. */
    public ChatMessage(Role role, Object content) {
        this(Objects.requireNonNull(role, "role").wireName(), content);
    }

    /**
     * The typed role of this value. Throws
     * {@link IllegalArgumentException} for a value outside the closed
     * set, which {@link #role()} still returns verbatim.
     */
    public Role typedRole() {
        return Role.fromWireName(role);
    }

    /** Creates a system message. */
    public static ChatMessage system(String content) {
        return new ChatMessage(Role.SYSTEM, content);
    }

    /** Creates a user message. */
    public static ChatMessage user(String content) {
        return new ChatMessage(Role.USER, content);
    }

    /** Creates a user message from typed content parts. */
    public static ChatMessage userParts(List<ContentPart> parts) {
        return new ChatMessage(
            Role.USER, List.copyOf(Objects.requireNonNull(parts, "parts")));
    }

    /** Creates an assistant message. */
    public static ChatMessage assistant(String content) {
        return new ChatMessage(Role.ASSISTANT, content);
    }

    /** Creates an assistant message from typed content parts. */
    public static ChatMessage assistantParts(List<ContentPart> parts) {
        return new ChatMessage(
            Role.ASSISTANT,
            List.copyOf(Objects.requireNonNull(parts, "parts")));
    }

    /** Creates a tool message. */
    public static ChatMessage tool(String content) {
        return new ChatMessage(Role.TOOL, content);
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
            if (ContentPart.Type.TEXT.wireName().equals(part.type())
                && part.text() != null) {
                builder.append(part.text());
            }
        }
        return builder.toString();
    }
}
