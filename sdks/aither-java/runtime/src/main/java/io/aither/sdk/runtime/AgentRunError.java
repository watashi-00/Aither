package io.aither.sdk.runtime;

/**
 * Structured failure detail for an agent run that did not complete.
 *
 * @param code stable machine-readable error code
 * @param message human-readable detail
 * @param tool tool name involved in the stop, when applicable
 * @param callId tool call identifier involved in the stop, when applicable
 */
public record AgentRunError(
    String code,
    String message,
    String tool,
    String callId
) {}
