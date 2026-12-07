package io.aither.sdk.runtime;

import java.util.Objects;

/**
 * Configuration for one resident Aitheron.
 *
 * @param name unique host-selected name for this Aitheron
 * @param instructions system instructions applied to its chat turns
 * @param sessionId stable host-selected session ID when a SessionStore is configured
 */
public record AitheronConfig(String name, String instructions, String sessionId) {
    /** Retains the original constructor for Aitherons without a SessionStore. */
    public AitheronConfig(String name, String instructions) {
        this(name, instructions, null);
    }

    /** Validates the identity and instruction fields. */
    public AitheronConfig {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(instructions, "instructions");
        if (name.isBlank()) {
            throw new IllegalArgumentException("Aitheron name must not be blank");
        }
        if (sessionId != null && sessionId.isBlank()) {
            throw new IllegalArgumentException("sessionId must not be blank");
        }
    }

    /** Returns a builder for a named Aitheron configuration. */
    public static Builder builder() {
        return new Builder();
    }

    public static final class Builder {
        private String name;
        private String instructions = "";
        private String sessionId;

        private Builder() {}

        /** Sets the unique Aitheron name. */
        public Builder name(String name) {
            this.name = name;
            return this;
        }

        /** Sets the system instructions. */
        public Builder instructions(String instructions) {
            this.instructions = instructions;
            return this;
        }

        /** Sets the stable host-selected session ID for a configured SessionStore. */
        public Builder sessionId(String sessionId) {
            this.sessionId = sessionId;
            return this;
        }

        /** Validates and builds the configuration. */
        public AitheronConfig build() {
            return new AitheronConfig(name, instructions, sessionId);
        }
    }
}
