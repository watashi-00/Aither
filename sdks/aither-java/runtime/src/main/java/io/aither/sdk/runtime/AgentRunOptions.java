package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.internal.configuration.ProviderConfiguration;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.function.Consumer;

/**
 * Bounded policy for one agent run.
 *
 * <p>Limits are hard: {@code maxSteps} provider calls,
 * {@code maxToolCalls} tool executions including retries,
 * {@code maxTotalTokens} summed provider-reported tokens, and
 * {@code maxDurationMillis} as the run deadline. Tools named in
 * {@code approvalTools} require an {@link AgentApprovalHandler}
 * decision before execution. {@code toolRetries} grants a per-tool
 * retry budget for execution failures and should only name idempotent
 * tools.</p>
 */
public final class AgentRunOptions {
    private static final Set<String> AGENT_RUNTIME_OPTION_KEYS =
        Set.of(
            "max_steps",
            "max_tool_calls",
            "max_total_tokens",
            "max_duration_ms",
            "approval",
            "tool_retries",
            "on_event");

    private final Integer maxSteps;
    private final Integer maxToolCalls;
    private final Long maxTotalTokens;
    private final Long maxDurationMillis;
    private final List<String> approvalTools;
    private final Long approvalTimeoutMillis;
    private final AgentApprovalHandler approvalHandler;
    private final Map<String, Integer> toolRetries;
    private final Consumer<AgentEvent> onEvent;
    private final Map<String, Object> chatOptions;

    private AgentRunOptions(Builder builder) {
        this.maxSteps = builder.maxSteps;
        this.maxToolCalls = builder.maxToolCalls;
        this.maxTotalTokens = builder.maxTotalTokens;
        this.maxDurationMillis = builder.maxDurationMillis;
        this.approvalTools = List.copyOf(builder.approvalTools);
        this.approvalTimeoutMillis = builder.approvalTimeoutMillis;
        this.approvalHandler = builder.approvalHandler;
        this.toolRetries = Map.copyOf(builder.toolRetries);
        this.onEvent = builder.onEvent;
        this.chatOptions = Map.copyOf(builder.chatOptions);
        if (!approvalTools.isEmpty() && approvalHandler == null) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "approvalTools requires an approvalHandler");
        }
    }

    /** Returns default options: 8 steps and the Runtime tool limit. */
    public static AgentRunOptions defaults() {
        return builder().build();
    }

    /** Returns a builder for agent run options. */
    public static Builder builder() {
        return new Builder();
    }

    AgentApprovalHandler approvalHandler() {
        return approvalHandler;
    }

    /**
     * Delivers one event to the observer. The observer is isolated,
     * matching observability listeners: a throwing observer never
     * fails the run, blocks an approval dispatch, or destroys a
     * terminal event that already exists.
     */
    void notifyEvent(AgentEvent event) {
        if (onEvent == null) {
            return;
        }
        try {
            onEvent.accept(event);
        } catch (RuntimeException | Error ignored) {
            // Observer failures are isolated from the run.
        }
    }

    /** Runtime policy map; host callbacks never cross the boundary. */
    Map<String, Object> toRuntimeOptions() {
        Map<String, Object> options = new LinkedHashMap<>(chatOptions);
        if (maxSteps != null) {
            options.put("max_steps", maxSteps);
        }
        if (maxToolCalls != null) {
            options.put("max_tool_calls", maxToolCalls);
        }
        if (maxTotalTokens != null) {
            options.put("max_total_tokens", maxTotalTokens);
        }
        if (maxDurationMillis != null) {
            options.put("max_duration_ms", maxDurationMillis);
        }
        if (!approvalTools.isEmpty() || approvalTimeoutMillis != null) {
            Map<String, Object> approval = new LinkedHashMap<>();
            approval.put("tools", approvalTools);
            if (approvalTimeoutMillis != null) {
                approval.put("timeout_ms", approvalTimeoutMillis);
            }
            options.put("approval", Map.copyOf(approval));
        }
        if (!toolRetries.isEmpty()) {
            options.put("tool_retries", toolRetries);
        }
        return Map.copyOf(options);
    }

    public static final class Builder {
        private Integer maxSteps;
        private Integer maxToolCalls;
        private Long maxTotalTokens;
        private Long maxDurationMillis;
        private List<String> approvalTools = List.of();
        private Long approvalTimeoutMillis;
        private AgentApprovalHandler approvalHandler;
        private Map<String, Integer> toolRetries = Map.of();
        private Consumer<AgentEvent> onEvent;
        private Map<String, Object> chatOptions = Map.of();

        private Builder() {}

        /** Maximum provider calls; defaults to 8. */
        public Builder maxSteps(int maxSteps) {
            if (maxSteps < 1) {
                throw new IllegalArgumentException("maxSteps must be positive");
            }
            this.maxSteps = maxSteps;
            return this;
        }

        /** Maximum tool executions including retries; defaults to the Runtime limit. */
        public Builder maxToolCalls(int maxToolCalls) {
            if (maxToolCalls < 0) {
                throw new IllegalArgumentException(
                    "maxToolCalls must not be negative");
            }
            this.maxToolCalls = maxToolCalls;
            return this;
        }

        /** Maximum summed provider-reported tokens for the run. */
        public Builder maxTotalTokens(long maxTotalTokens) {
            if (maxTotalTokens < 1) {
                throw new IllegalArgumentException(
                    "maxTotalTokens must be positive");
            }
            this.maxTotalTokens = maxTotalTokens;
            return this;
        }

        /** Run deadline in milliseconds; caps the Runtime total timeout. */
        public Builder maxDurationMillis(long maxDurationMillis) {
            if (maxDurationMillis < 1) {
                throw new IllegalArgumentException(
                    "maxDurationMillis must be positive");
            }
            this.maxDurationMillis = maxDurationMillis;
            return this;
        }

        /** Tools that require host approval before execution. */
        public Builder approvalTools(List<String> approvalTools) {
            Objects.requireNonNull(approvalTools, "approvalTools");
            for (String name : approvalTools) {
                if (name == null || name.isBlank()) {
                    throw new IllegalArgumentException(
                        "approvalTools must contain non-blank tool names");
                }
            }
            this.approvalTools = List.copyOf(approvalTools);
            return this;
        }

        /** Approval decision deadline; defaults to 30000 milliseconds. */
        public Builder approvalTimeoutMillis(long approvalTimeoutMillis) {
            if (approvalTimeoutMillis < 1) {
                throw new IllegalArgumentException(
                    "approvalTimeoutMillis must be positive");
            }
            this.approvalTimeoutMillis = approvalTimeoutMillis;
            return this;
        }

        /** Handler deciding approvals for {@link #approvalTools(List)}. */
        public Builder approvalHandler(AgentApprovalHandler approvalHandler) {
            this.approvalHandler = Objects.requireNonNull(
                approvalHandler, "approvalHandler");
            return this;
        }

        /** Per-tool retry budget for execution failures; idempotent tools only. */
        public Builder toolRetries(Map<String, Integer> toolRetries) {
            Objects.requireNonNull(toolRetries, "toolRetries");
            for (Map.Entry<String, Integer> entry : toolRetries.entrySet()) {
                if (entry.getKey() == null || entry.getKey().isBlank()
                    || entry.getValue() == null
                    || entry.getValue() < 0 || entry.getValue() > 10) {
                    throw new IllegalArgumentException(
                        "toolRetries values must be integers from 0 to 10");
                }
            }
            this.toolRetries = Map.copyOf(toolRetries);
            return this;
        }

        /**
         * Observer for step events, including approval requests. A
         * throwing observer never fails the run or destroys its
         * terminal result.
         */
        public Builder onEvent(Consumer<AgentEvent> onEvent) {
            this.onEvent = Objects.requireNonNull(onEvent, "onEvent");
            return this;
        }

        /** Provider generation options, in the same shape as chat options. */
        public Builder chatOptions(Map<String, ?> chatOptions) {
            Objects.requireNonNull(chatOptions, "chatOptions");
            ProviderConfiguration.rejectInternalOptions(chatOptions);
            // Agent policy keys merge into the same Runtime options
            // table as chat options; a chat entry using one would
            // silently replace or bypass the declared agent policy.
            for (String name : chatOptions.keySet()) {
                if (AGENT_RUNTIME_OPTION_KEYS.contains(name)) {
                    throw new IllegalArgumentException(
                        "Chat option " + name
                            + " is an agent run option; set it on the"
                            + " agent run options, not in chatOptions");
                }
            }
            Map<String, Object> values = new LinkedHashMap<>();
            chatOptions.forEach((name, value) -> values.put(
                Objects.requireNonNull(name, "chat option name"),
                Objects.requireNonNull(value, "chat option value")));
            this.chatOptions = Map.copyOf(values);
            return this;
        }

        /** Creates immutable agent run options. */
        public AgentRunOptions build() {
            return new AgentRunOptions(this);
        }
    }
}
