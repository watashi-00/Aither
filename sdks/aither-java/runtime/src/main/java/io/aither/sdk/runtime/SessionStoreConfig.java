package io.aither.sdk.runtime;

import io.aither.sdk.internal.configuration.ProviderConfiguration;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** Typed builder for a SessionStore adapter and its adapter-specific settings. */
public final class SessionStoreConfig {
    private final String provider;
    private final Map<String, Object> options;

    private SessionStoreConfig(String provider, Map<String, Object> options) {
        this.provider = ProviderConfiguration.validateName(provider);
        this.options = Map.copyOf(options);
    }

    /** Returns a builder for the selected adapter. */
    public static Builder builder(String provider) {
        return new Builder(provider);
    }

    /** Returns the selected adapter identifier. */
    public String provider() {
        return provider;
    }

    /** Returns the immutable adapter-specific options. */
    public Map<String, Object> options() {
        return options;
    }

    /** Builder for one SessionStore configuration. */
    public static final class Builder {
        private final String provider;
        private final Map<String, Object> options = new LinkedHashMap<>();

        private Builder(String provider) {
            this.provider = ProviderConfiguration.validateName(provider);
        }

        /** Sets the adapter Lua module path. */
        public Builder modulePath(String modulePath) {
            if (modulePath == null || modulePath.isBlank()) {
                throw new IllegalArgumentException("modulePath must not be blank");
            }
            return option("module_path", modulePath);
        }

        /** Sets the adapter Lua module path. */
        public Builder modulePath(Path modulePath) {
            return modulePath(Objects.requireNonNull(modulePath, "modulePath").toString());
        }

        /** Adds an adapter-specific option. */
        public Builder option(String name, Object value) {
            ProviderConfiguration.putOption(options, name, value);
            return this;
        }

        /** Adds adapter-specific options. */
        public Builder options(Map<String, ?> values) {
            Objects.requireNonNull(values, "values");
            values.forEach(this::option);
            return this;
        }

        /** Creates an immutable SessionStore configuration. */
        public SessionStoreConfig build() {
            return new SessionStoreConfig(provider, options);
        }
    }
}
