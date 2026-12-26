package io.aither.sdk.runtime;

import java.util.LinkedHashMap;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * History compaction policy for one resident Aitheron.
 *
 * <p>Declaring this configuration enables compaction unless
 * {@code enabled} is explicitly {@code false}. Enabled compaction
 * requires a {@code contextBudget} on the Aitheron, because crossing
 * that budget is what triggers compaction: older turns are replaced by
 * a summary block while the most recent turns stay verbatim.</p>
 *
 * @param enabled whether compaction is enabled; defaults to {@code true}
 *                when this configuration is declared
 * @param summarization how compacted turns are summarized; defaults to
 *                      {@link Summarization#PROVIDER}
 * @param keepRecentTurns recent turns kept verbatim when compaction
 *                        runs; defaults to 4
 */
public record AitheronCompactionConfig(
    @Nullable Boolean enabled,
    @Nullable Summarization summarization,
    @Nullable Integer keepRecentTurns
) {
    /** How compacted turns are summarized. */
    public enum Summarization {
        /** The Aitheron's own chat provider summarizes the compacted turns. */
        PROVIDER("provider"),
        /** An extractive summary is built locally, without a provider call. */
        DETERMINISTIC("deterministic"),
        /** Older turns are dropped without adding to the summary. */
        OFF("off");

        private final String wireName;

        Summarization(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code deterministic}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code deterministic}. */
        public static Summarization fromWireName(String wireName) {
            for (Summarization summarization : values()) {
                if (summarization.wireName.equals(wireName)) {
                    return summarization;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported compaction summarization: " + wireName);
        }
    }

    /** Validates the compaction fields. */
    public AitheronCompactionConfig {
        if (keepRecentTurns != null && keepRecentTurns < 0) {
            throw new IllegalArgumentException(
                "keepRecentTurns must be a non-negative integer");
        }
    }

    /** Returns a builder for a compaction configuration. */
    public static Builder builder() {
        return new Builder();
    }

    /** Returns the Runtime configuration value for this policy. */
    Map<String, Object> toRuntimeValue() {
        Map<String, Object> value = new LinkedHashMap<>();
        if (enabled != null) {
            value.put("enabled", enabled);
        }
        if (summarization != null) {
            value.put("summarization", summarization.wireName());
        }
        if (keepRecentTurns != null) {
            value.put("keep_recent_turns", keepRecentTurns);
        }
        return value;
    }

    public static final class Builder {
        private Boolean enabled;
        private Summarization summarization;
        private Integer keepRecentTurns;

        private Builder() {}

        /**
         * Sets whether compaction is enabled. Declaring the
         * configuration enables compaction unless this is
         * {@code false}.
         */
        public Builder enabled(Boolean enabled) {
            this.enabled = enabled;
            return this;
        }

        /** Sets how compacted turns are summarized. */
        public Builder summarization(Summarization summarization) {
            this.summarization = summarization;
            return this;
        }

        /** Sets how many recent turns stay verbatim when compaction runs. */
        public Builder keepRecentTurns(Integer keepRecentTurns) {
            this.keepRecentTurns = keepRecentTurns;
            return this;
        }

        /** Validates and builds the configuration. */
        public AitheronCompactionConfig build() {
            return new AitheronCompactionConfig(
                enabled, summarization, keepRecentTurns);
        }
    }
}
