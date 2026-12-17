package io.aither.sdk.runtime;

import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * Configuration for one resident Aitheron.
 *
 * @param name unique host-selected name for this Aitheron
 * @param instructions system instructions applied to its chat turns
 * @param sessionId stable host-selected session ID when a SessionStore is configured
 * @param provider optional name of a chat provider declared through
 *     {@link AitherRuntimeBuilder#namedChatProvider(String, io.aither.sdk.chat.ChatProviderConfig)};
 *     defaults to the Runtime-level chat provider
 * @param providerOptions optional provider-specific options merged over Runtime-level options
 * @param tools optional allowed subset of Runtime-registered tool names for this Aitheron
 * @param contextBudget optional maximum estimated token budget for this Aitheron's context
 * @param tokenCounter optional token counter for this Aitheron's context budget;
 *                     defaults to the Runtime-level counter
 */
public record AitheronConfig(
    String name,
    String instructions,
    String sessionId,
    String provider,
    Map<String, Object> providerOptions,
    List<String> tools,
    Integer contextBudget,
    TokenCounter tokenCounter
) {
    /** Retains the original constructor for Aitherons without a SessionStore. */
    public AitheronConfig(String name, String instructions) {
        this(name, instructions, null, null, null, null, null, null);
    }

    /** Retains the constructor without a token counter. */
    public AitheronConfig(
        String name,
        String instructions,
        String sessionId,
        String provider,
        Map<String, Object> providerOptions,
        List<String> tools,
        Integer contextBudget
    ) {
        this(name, instructions, sessionId, provider, providerOptions, tools,
            contextBudget, null);
    }

    /** Validates the identity, instruction, policy, and budget fields. */
    public AitheronConfig {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(instructions, "instructions");
        if (name.isBlank()) {
            throw new IllegalArgumentException("Aitheron name must not be blank");
        }
        if (sessionId != null && sessionId.isBlank()) {
            throw new IllegalArgumentException("sessionId must not be blank");
        }
        if (provider != null && provider.isBlank()) {
            throw new IllegalArgumentException("provider must not be blank");
        }
        if (tools != null) {
            java.util.Set<String> seen = new java.util.HashSet<>();
            for (String tool : tools) {
                if (tool == null || tool.isBlank()) {
                    throw new IllegalArgumentException("tool name must not be blank");
                }
                if (!seen.add(tool)) {
                    throw new IllegalArgumentException("duplicate tool name: " + tool);
                }
            }
        }
        if (contextBudget != null && contextBudget <= 0) {
            throw new IllegalArgumentException("contextBudget must be a positive integer");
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
        private String provider;
        private Map<String, Object> providerOptions;
        private List<String> tools;
        private Integer contextBudget;
        private TokenCounter tokenCounter;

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

        /**
         * Sets the declared named chat provider for this Aitheron. The name
         * must be declared on the Runtime builder; an unknown name fails
         * Aitheron creation. Defaults to the Runtime-level chat provider
         * when not set.
         */
        public Builder provider(String provider) {
            this.provider = provider;
            return this;
        }

        /**
         * Sets provider-specific options merged over Runtime-level options.
         */
        public Builder providerOptions(Map<String, Object> providerOptions) {
            this.providerOptions = providerOptions;
            return this;
        }

        /**
         * Sets the allowed subset of Runtime-registered tool names for this Aitheron.
         */
        public Builder tools(List<String> tools) {
            this.tools = tools;
            return this;
        }

        /**
         * Sets the maximum estimated token budget for this Aitheron's context.
         * Must be a positive integer when provided.
         */
        public Builder contextBudget(Integer contextBudget) {
            this.contextBudget = contextBudget;
            return this;
        }

        /**
         * Sets the token counter for this Aitheron's context budget.
         * Defaults to the Runtime-level counter when not set.
         */
        public Builder tokenCounter(TokenCounter tokenCounter) {
            this.tokenCounter = tokenCounter;
            return this;
        }

        /** Validates and builds the configuration. */
        public AitheronConfig build() {
            return new AitheronConfig(name, instructions, sessionId, provider, providerOptions, tools, contextBudget, tokenCounter);
        }
    }
}
