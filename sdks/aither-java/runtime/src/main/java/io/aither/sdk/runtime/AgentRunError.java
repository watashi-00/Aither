package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import java.util.Objects;
import org.jspecify.annotations.Nullable;

/**
 * Structured failure detail for an agent run that did not complete.
 *
 * @param code stable structured error code; an unrecognized code from
 *     a newer Runtime degrades to {@link AitherErrorCode#UNKNOWN}
 * @param rawCode wire code exactly as the Runtime sent it
 * @param message human-readable detail
 * @param tool tool name involved in the stop, when applicable
 * @param callId tool call identifier involved in the stop, when applicable
 */
public record AgentRunError(
    AitherErrorCode code,
    String rawCode,
    @Nullable String message,
    @Nullable String tool,
    @Nullable String callId
) {
    public AgentRunError {
        Objects.requireNonNull(code, "code");
        Objects.requireNonNull(rawCode, "rawCode");
    }

    /** Creates an error from a wire code, preserving it verbatim. */
    public AgentRunError(
        String rawCode,
        String message,
        String tool,
        String callId
    ) {
        this(
            AitherErrorCode.fromWireName(rawCode),
            Objects.requireNonNull(rawCode, "rawCode"),
            message,
            tool,
            callId);
    }
}
