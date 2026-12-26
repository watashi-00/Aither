package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.error.AitherErrorCode;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * One agent-loop step event.
 *
 * <p>Fields that do not apply to a type are null or
 * zero. Terminal events carry the run {@code result}; {@code completed}
 * also carries the final {@code response}.</p>
 */
public record AgentEvent(
    Type type,
    int step,
    @Nullable String id,
    @Nullable String name,
    int attempt,
    @Nullable Boolean ok,
    @Nullable Long durationMillis,
    @Nullable AitherErrorCode errorCode,
    @Nullable Integer toolCalls,
    @Nullable String finishReason,
    @Nullable List<AgentApprovalRequest> approvals,
    @Nullable ChatResponse response,
    @Nullable AgentRunResult result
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

}
