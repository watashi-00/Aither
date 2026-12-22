package io.aither.sdk.chat;

import io.aither.sdk.internal.configuration.ProviderConfiguration;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** Provider-specific generation settings with a fluent Java builder. */
public final class ChatOptions {
    private final Map<String, Object> values;

    private ChatOptions(Map<String, Object> values) {
        this.values = Map.copyOf(values);
    }

    /** Returns a builder for provider-specific generation options. */
    public static Builder builder() {
        return new Builder();
    }

    /** Returns the immutable provider-specific option values. */
    public Map<String, Object> asMap() {
        return values;
    }

    public static final class Builder {
        private final Map<String, Object> values = new LinkedHashMap<>();

        private Builder() {}

        /** Adds one provider-specific generation option. */
        public Builder option(String name, Object value) {
            if (name == null || name.isBlank()) {
                throw new IllegalArgumentException("Option name must not be blank");
            }
            ProviderConfiguration.rejectInternalOption(name);
            values.put(name, Objects.requireNonNull(value, "value"));
            return this;
        }

        /** Adds provider-specific generation options. */
        public Builder options(Map<String, ?> options) {
            Objects.requireNonNull(options, "options");
            options.forEach(this::option);
            return this;
        }

        /** Creates an immutable options value. */
        public ChatOptions build() {
            return new ChatOptions(values);
        }
    }
}
