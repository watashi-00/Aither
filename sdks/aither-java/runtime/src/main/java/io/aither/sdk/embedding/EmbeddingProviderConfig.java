package io.aither.sdk.embedding;

import io.aither.sdk.internal.configuration.ProviderConfiguration;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** Typed builder for an embedding provider and its provider-specific settings. */
public final class EmbeddingProviderConfig {
    private final String provider;
    private final Map<String, Object> options;

    private EmbeddingProviderConfig(String provider, Map<String, Object> options) {
        this.provider = ProviderConfiguration.validateName(provider);
        this.options = Map.copyOf(options);
    }

    /** Returns a builder for the selected provider. */
    public static Builder builder(String provider) {
        return new Builder(provider);
    }

    /** Returns the selected provider identifier. */
    public String provider() {
        return provider;
    }

    /** Returns the immutable provider-specific options. */
    public Map<String, Object> options() {
        return options;
    }

    /** Builder for one embedding provider configuration. */
    public static final class Builder {
        private final String provider;
        private final Map<String, Object> options = new LinkedHashMap<>();

        private Builder(String provider) {
            this.provider = ProviderConfiguration.validateName(provider);
        }

        /** Selects a provider model. */
        public Builder model(String model) {
            if (model == null || model.isBlank()) {
                throw new IllegalArgumentException("model must not be blank");
            }
            return option("model", model);
        }

        /** Sets the provider Lua module path. */
        public Builder modulePath(String modulePath) {
            if (modulePath == null || modulePath.isBlank()) {
                throw new IllegalArgumentException("modulePath must not be blank");
            }
            return option("module_path", modulePath);
        }

        /** Sets the provider Lua module path. */
        public Builder modulePath(Path modulePath) {
            return modulePath(Objects.requireNonNull(modulePath, "modulePath").toString());
        }

        /** Adds an adapter-specific option. */
        public Builder option(String name, Object value) {
            ProviderConfiguration.putOption(options, name, value);
            return this;
        }

        /** Creates an immutable provider configuration. */
        public EmbeddingProviderConfig build() {
            return new EmbeddingProviderConfig(provider, options);
        }
    }
}
