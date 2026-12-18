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
) {}
