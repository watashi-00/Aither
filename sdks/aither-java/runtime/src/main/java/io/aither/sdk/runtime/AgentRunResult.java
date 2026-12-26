package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatUsage;
import java.util.List;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Terminal outcome of a bounded agent run.
 *
 * @param stopReason why the run stopped
 * @param steps provider calls made
 * @param toolCalls tool executions attempted, including retries
 * @param response final response when the run completed, otherwise null
 * @param lastResponse most recent provider response, when any step ran
 * @param toolMessages assistant tool-call and tool result messages, in order
 * @param messages full working transcript at the stop point
 * @param usage summed provider-reported usage, when reported
 * @param error structured failure detail when the run did not complete
 */
public record AgentRunResult(
    AgentStopReason stopReason,
    int steps,
    int toolCalls,
    @Nullable ChatResponse response,
    @Nullable ChatResponse lastResponse,
    List<Map<String, Object>> toolMessages,
    List<Map<String, Object>> messages,
    @Nullable ChatUsage usage,
    @Nullable AgentRunError error
) {

    /** Returns whether the run completed with a final response. */
    public boolean completed() {
        return stopReason == AgentStopReason.COMPLETED;
    }
}
