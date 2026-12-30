package io.aither.sdk.runtime;

import org.jspecify.annotations.Nullable;

/** Why an agent run stopped. Every run ends in exactly one reason. */
public enum AgentStopReason {
    COMPLETED("completed"),
    MAX_STEPS("max_steps"),
    APPROVAL_DENIED("approval_denied"),
    TOOL_BUDGET_EXHAUSTED("tool_budget_exhausted"),
    TOKEN_BUDGET_EXHAUSTED("token_budget_exhausted"),
    DEADLINE_EXCEEDED("deadline_exceeded"),
    CANCELLED("cancelled"),
    PROVIDER_ERROR("provider_error"),
    /** A stop reason from a newer Runtime that this SDK does not know. */
    UNKNOWN("unknown");

    private final String wireName;

    AgentStopReason(String wireName) {
        this.wireName = wireName;
    }

    /** Returns the Runtime wire name, for example {@code max_steps}. */
    public String wireName() {
        return wireName;
    }

    /**
     * Resolves a Runtime wire name such as {@code max_steps}. An
     * unrecognized or null wire name resolves to {@link #UNKNOWN}
     * instead of throwing, so a newer Runtime cannot break result
     * handling in an older SDK.
     */
    public static AgentStopReason fromWireName(@Nullable String wireName) {
        for (AgentStopReason reason : values()) {
            if (reason.wireName.equals(wireName)) {
                return reason;
            }
        }
        return UNKNOWN;
    }
}
