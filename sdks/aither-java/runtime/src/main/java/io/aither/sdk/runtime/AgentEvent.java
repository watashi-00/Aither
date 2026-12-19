package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatResponse;
import java.util.List;

/**
 * One agent-loop step event.
 *
 * <p>{@code type} is {@code step_started}, {@code step_completed},
 * {@code tool_call_started}, {@code tool_call_finished},
 * {@code approval_requested}, or the terminal {@code completed} /
 * {@code stopped}. Fields that do not apply to a type are null or
 * zero. Terminal events carry the run {@code result}; {@code completed}
 * also carries the final {@code response}.</p>
 */
public record AgentEvent(
    String type,
    int step,
    String id,
    String name,
    int attempt,
    Boolean ok,
    Long durationMillis,
    String errorCode,
    Integer toolCalls,
    String finishReason,
    List<AgentApprovalRequest> approvals,
    ChatResponse response,
    AgentRunResult result
) {
    /** Kind of an agent-loop step event. */
    public enum Type {
        /** A step started. */
        STEP_STARTED("step_started"),
        /** A step completed. */
        STEP_COMPLETED("step_completed"),
        /** A tool call started. */
        TOOL_CALL_STARTED("tool_call_started"),
        /** A tool call finished. */
        TOOL_CALL_FINISHED("tool_call_finished"),
        /** Tool approval was requested. */
        APPROVAL_REQUESTED("approval_requested"),
        /** The run completed with a final response. */
        COMPLETED("completed"),
        /** The run stopped without completing. */
        STOPPED("stopped");

        private final String wireName;

        Type(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code step_started}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code step_started}. */
        public static Type fromWireName(String wireName) {
            for (Type value : values()) {
                if (value.wireName.equals(wireName)) {
                    return value;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported agent event type: " + wireName);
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
