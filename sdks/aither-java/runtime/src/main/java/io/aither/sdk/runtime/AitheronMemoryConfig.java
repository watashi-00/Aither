package io.aither.sdk.runtime;

import java.util.LinkedHashMap;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Long-term memory policy for one resident Aitheron.
 *
 * <p>Declaring this configuration enables memory unless
 * {@code enabled} is explicitly {@code false}. Enabled memory requires
 * a stable {@code sessionId} (the memory namespace), a configured
 * VectorStore that honors metadata filters, and a configured embedding
 * provider; missing prerequisites fail Aitheron creation. Memory is
 * only ever written explicitly through {@link Aitheron#remember(String)};
 * chat turns are never remembered silently.</p>
 *
 * @param enabled whether memory is enabled; defaults to {@code true}
 *                when this configuration is declared
 * @param writePolicy whether explicit memory writes are accepted;
 *                    defaults to {@link WritePolicy#EXPLICIT}
 * @param retrieveLimit maximum memory facts retrieved per turn;
 *                      defaults to 5
 */
public record AitheronMemoryConfig(
    @Nullable Boolean enabled,
    @Nullable WritePolicy writePolicy,
    @Nullable Integer retrieveLimit
) {
    /** Whether explicit memory writes are accepted. */
    public enum WritePolicy {
        /** {@link Aitheron#remember(String)} writes are accepted. */
        EXPLICIT("explicit"),
        /** Memory writes are refused; retrieval still works. */
        OFF("off");

        private final String wireName;

        WritePolicy(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code explicit}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code explicit}. */
        public static WritePolicy fromWireName(String wireName) {
            for (WritePolicy policy : values()) {
                if (policy.wireName.equals(wireName)) {
                    return policy;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported memory write policy: " + wireName);
        }
    }

    /** Validates the memory fields. */
    public AitheronMemoryConfig {
        if (retrieveLimit != null && retrieveLimit <= 0) {
            throw new IllegalArgumentException(
                "retrieveLimit must be a positive integer");
        }
    }

    /** Returns a builder for a memory configuration. */
    public static Builder builder() {
        return new Builder();
    }

    /** Returns the Runtime configuration value for this policy. */
    Map<String, Object> toRuntimeValue() {
        Map<String, Object> value = new LinkedHashMap<>();
        if (enabled != null) {
            value.put("enabled", enabled);
        }
        if (writePolicy != null) {
            value.put("write_policy", writePolicy.wireName());
        }
        if (retrieveLimit != null) {
            value.put("retrieve_limit", retrieveLimit);
        }
        return value;
    }

    public static final class Builder {
        private Boolean enabled;
        private WritePolicy writePolicy;
        private Integer retrieveLimit;

        private Builder() {}

        /**
         * Sets whether memory is enabled. Declaring the configuration
         * enables memory unless this is {@code false}.
         */
        public Builder enabled(Boolean enabled) {
            this.enabled = enabled;
            return this;
        }

        /** Sets whether explicit memory writes are accepted. */
        public Builder writePolicy(WritePolicy writePolicy) {
            this.writePolicy = writePolicy;
            return this;
        }

        /** Sets the maximum memory facts retrieved per turn. */
        public Builder retrieveLimit(Integer retrieveLimit) {
            this.retrieveLimit = retrieveLimit;
            return this;
        }

        /** Validates and builds the configuration. */
        public AitheronMemoryConfig build() {
            return new AitheronMemoryConfig(enabled, writePolicy, retrieveLimit);
        }
    }
}
