package io.aither.sdk.runtime;

import org.jspecify.annotations.Nullable;

/**
 * Host decision for one tool approval request.
 *
 * @param approved whether the tool may execute
 * @param reason optional denial reason recorded in the run result
 */
public record AgentApprovalDecision(boolean approved, @Nullable String reason) {

    /** Approves the tool call. */
    public static AgentApprovalDecision approve() {
        return new AgentApprovalDecision(true, null);
    }

    /** Denies the tool call with a reason recorded in the run result. */
    public static AgentApprovalDecision deny(String reason) {
        return new AgentApprovalDecision(false, reason);
    }
}
