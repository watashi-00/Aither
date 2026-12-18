package io.aither.sdk.runtime;

/**
 * Decides tool approvals for an agent run.
 *
 * <p>The handler runs on a daemon worker thread bounded by the approval
 * timeout. An exception, a {@code null} decision, or a timeout denies
 * the tool; approval is never granted by default. Handlers that block
 * should honor thread interruption.</p>
 */
@FunctionalInterface
public interface AgentApprovalHandler {
    AgentApprovalDecision decide(AgentApprovalRequest request);
}
