package io.aither.sdk.runtime;

import java.util.Map;

/**
 * One completed observability span from the Runtime: a provider call,
 * tool call, retrieval, embedding, agent step, agent run, retry, or hook
 * failure. Fields that do not apply to the event type are {@code null}.
 * Prompt and tool payloads are absent unless the host opted in through
 * {@link ObservabilityConfig}.
 *
 * @param type event type, for example {@code provider} or {@code tool}
 * @param operation operation name, for example {@code chat} or {@code run}
 * @param id event identifier; the tool call id for tool events
 * @param sequence monotonic sequence within the Runtime
 * @param timestamp emission time in epoch seconds
 * @param traceId trace correlating one turn or operation tree
 * @param spanId this span identifier
 * @param parentSpanId parent span identifier, when nested
 * @param aitheronId resident Aitheron that produced the event, when any
 * @param step agent step number, when inside an agent run
 * @param provider provider or vector store name, when applicable
 * @param model model name, when applicable
 * @param toolName tool name for tool events
 * @param durationMs span duration in milliseconds
 * @param outcome {@code success}, {@code error}, {@code timeout}, or
 *                {@code cancelled}
 * @param errorCode stable error category; messages are never exported
 * @param attempt retry or tool attempt number, when applicable
 * @param finishReason provider finish reason, when reported
 * @param stopReason agent run stop reason, when applicable
 * @param steps provider calls in an agent run or step
 * @param toolCalls tool executions in an agent run or step
 * @param inputCount embedding inputs in one call
 * @param resultCount retrieval results returned
 * @param documentCount documents indexed or deleted
 * @param dimensions embedding dimensions, when reported
 * @param usage provider-reported token usage, when reported
 * @param cost estimated cost from the host price table, when priced
 * @param payload bounded payload, only with host opt-in
 */
public record ObservabilityEvent(
    String type,
    String operation,
    String id,
    Long sequence,
    Long timestamp,
    String traceId,
    String spanId,
    String parentSpanId,
    Long aitheronId,
    Long step,
    String provider,
    String model,
    String toolName,
    Double durationMs,
    String outcome,
    String errorCode,
    Long attempt,
    String finishReason,
    String stopReason,
    Long steps,
    Long toolCalls,
    Long inputCount,
    Long resultCount,
    Long documentCount,
    Long dimensions,
    Usage usage,
    Cost cost,
    Map<String, Object> payload
) {
    /**
     * Provider-reported token usage. Fields the provider did not report
     * stay {@code null}; they are never estimated.
     *
     * @param promptTokens prompt tokens, when reported
     * @param completionTokens completion tokens, when reported
     * @param totalTokens total tokens, when reported
     */
    public record Usage(
        Long promptTokens,
        Long completionTokens,
        Long totalTokens
    ) {}

    /**
     * Estimated cost from the host price table.
     *
     * @param amount estimated amount in {@code currency}
     * @param currency host-declared currency label
     */
    public record Cost(double amount, String currency) {}
}
