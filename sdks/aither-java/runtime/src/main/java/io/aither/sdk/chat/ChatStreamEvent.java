package io.aither.sdk.chat;

/**
 * A streamed content delta or the final normalized chat response.
 *
 * @param type event type: {@code delta}, {@code reasoning_delta}, or
 *     {@code completed}
 * @param content incremental text for {@code delta} events, reasoning
 *     text for {@code reasoning_delta} events (never user-visible text)
 * @param response final response for {@code completed} events
 */
public record ChatStreamEvent(String type, String content, ChatResponse response) {
    /** Kind of a streamed chat event. */
    public enum Type {
        /** Incremental user-visible text. */
        DELTA("delta"),
        /** Incremental reasoning text. */
        REASONING_DELTA("reasoning_delta"),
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

    /**
     * The typed kind of this value. Throws
     * {@link IllegalArgumentException} for a value outside the closed
     * set, which {@link #type()} still returns verbatim.
     */
    public Type typedType() {
        return Type.fromWireName(type);
    }
}
