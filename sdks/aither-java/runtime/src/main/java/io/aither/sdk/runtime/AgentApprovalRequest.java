package io.aither.sdk.runtime;

import java.util.Map;

/**
 * One tool call waiting for host approval.
 *
 * @param id tool call identifier
 * @param name tool name
 * @param arguments validated tool arguments after Runtime hooks
 * @param step agent step the call belongs to
 * @param timeoutMillis approval decision deadline
 */
public record AgentApprovalRequest(
    String id,
    String name,
    Map<String, Object> arguments,
    int step,
    long timeoutMillis
) {}
