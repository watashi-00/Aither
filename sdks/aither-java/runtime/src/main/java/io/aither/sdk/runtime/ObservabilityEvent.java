package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * One completed observability span from the Runtime: a provider call,
 * tool call, retrieval, embedding, agent step, agent run, retry, or hook
 * failure. Fields that do not apply to the event type are {@code null}.
 * Prompt and tool payloads are absent unless the host opted in through
 * {@link ObservabilityConfig}.
 *
 * @param type event type, for example {@code provider} or {@code tool};
 *     telemetry names are open strings, not a closed set, so a newer
 *     Runtime can emit new span kinds without breaking older hosts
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
 * @param outcome span outcome, when reported
 * @param errorCode structured error code, when the span failed;
 *     messages are never exported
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
    @Nullable String type,
    @Nullable String operation,
    @Nullable String id,
    @Nullable Long sequence,
    @Nullable Long timestamp,
    @Nullable String traceId,
    @Nullable String spanId,
    @Nullable String parentSpanId,
    @Nullable Long aitheronId,
    @Nullable Long step,
    @Nullable String provider,
    @Nullable String model,
    @Nullable String toolName,
    @Nullable Double durationMs,
    @Nullable Outcome outcome,
    @Nullable AitherErrorCode errorCode,
    @Nullable Long attempt,
    @Nullable String finishReason,
    @Nullable AgentStopReason stopReason,
    @Nullable Long steps,
    @Nullable Long toolCalls,
    @Nullable Long inputCount,
    @Nullable Long resultCount,
    @Nullable Long documentCount,
    @Nullable Long dimensions,
    @Nullable Usage usage,
    @Nullable Cost cost,
    @Nullable Map<String, Object> payload
) {
    /** Outcome of a completed observability span. */
    public enum Outcome {
        /** The span completed successfully. */
        SUCCESS("success"),
        /** The span failed. */
        ERROR("error"),
        /** The span timed out. */
        TIMEOUT("timeout"),
        /** The span was cancelled. */
        CANCELLED("cancelled"),
        /** An outcome from a newer Runtime that this SDK does not know. */
        UNKNOWN("unknown");

        private final String wireName;

        Outcome(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code success}. */
        public String wireName() {
            return wireName;
        }

        /**
         * Resolves a Runtime wire name. An unrecognized or null wire
         * name resolves to {@link #UNKNOWN} instead of throwing:
         * telemetry must never fail the operation it describes.
         */
        public static Outcome fromWireName(String wireName) {
            for (Outcome outcome : values()) {
                if (outcome.wireName.equals(wireName)) {
                    return outcome;
                }
            }
            return UNKNOWN;
        }
    }

    /**
     * Provider-reported token usage. Fields the provider did not report
     * stay {@code null}; they are never estimated.
     *
     * @param promptTokens prompt tokens, when reported
     * @param completionTokens completion tokens, when reported
     * @param totalTokens total tokens, when reported
     */
    public record Usage(
        @Nullable Long promptTokens,
        @Nullable Long completionTokens,
        @Nullable Long totalTokens
    ) {}

    /**
     * Estimated cost from the host price table.
     *
     * @param amount estimated amount in {@code currency}
     * @param currency host-declared currency label
     */
    public record Cost(double amount, String currency) {}
}
