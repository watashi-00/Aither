package io.aither.sdk.chat;

import org.jspecify.annotations.Nullable;

/**
 * A streamed content delta or the final normalized chat response.
 *
 * @param type event kind
 * @param content incremental text for {@code delta} events, reasoning
 *     text for {@code reasoning_delta} events (never user-visible text)
 * @param response final response for {@code completed} events
 */
public record ChatStreamEvent(Type type, @Nullable String content, @Nullable ChatResponse response) {
    /** Kind of a streamed chat event. */
    public enum Type {
        /** Incremental user-visible text. */
        DELTA("delta"),
        /** Incremental reasoning text. */
        REASONING_DELTA("reasoning_delta"),
        /** A host tool call started; carries no delta content. */
        TOOL_CALL_STARTED("tool_call_started"),
        /** A host tool call finished; carries no delta content. */
        TOOL_CALL_FINISHED("tool_call_finished"),
        /** Final normalized response. */
        COMPLETED("completed");

        private final String wireName;

        Type(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code delta}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code delta}. */
        public static Type fromWireName(String wireName) {
            for (Type value : values()) {
                if (value.wireName.equals(wireName)) {
                    return value;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported chat stream event type: " + wireName);
        }
    }

}
