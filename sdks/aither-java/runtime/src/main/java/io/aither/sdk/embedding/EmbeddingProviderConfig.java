package io.aither.sdk.embedding;

import io.aither.sdk.internal.configuration.ProviderConfiguration;
import io.aither.sdk.runtime.ProviderResilience;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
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

        /** Sets this provider's attempt timeout budget in seconds. */
        public Builder timeoutSeconds(double timeout) {
            if (!Double.isFinite(timeout) || timeout <= 0) {
                throw new IllegalArgumentException(
                    "timeoutSeconds must be finite and positive");
            }
            return option("timeout", timeout);
        }

        /** Sets the retry, circuit-breaker, and rate-limit policy. */
        public Builder resilience(ProviderResilience resilience) {
            Objects.requireNonNull(resilience, "resilience");
            return option("resilience", resilience.asMap());
        }

        /** Appends one ordered fallback provider. */
        public Builder fallback(EmbeddingProviderConfig fallback) {
            Objects.requireNonNull(fallback, "fallback");
            if (fallback.options().containsKey("fallbacks")) {
                throw new IllegalArgumentException(
                    "fallback provider configurations cannot declare nested fallbacks");
            }
            @SuppressWarnings("unchecked")
            List<Map<String, Object>> existing = (List<Map<String, Object>>)
                options.getOrDefault("fallbacks", List.of());
            List<Map<String, Object>> fallbacks = new ArrayList<>(existing);
            if (fallbacks.size() >= 8) {
                throw new IllegalArgumentException(
                    "at most 8 fallback providers may be configured");
            }
            Map<String, Object> configuration = new LinkedHashMap<>(fallback.options());
            configuration.put("provider", fallback.provider());
            fallbacks.add(Map.copyOf(configuration));
            options.put("fallbacks", List.copyOf(fallbacks));
            return this;
        }

        /** Appends ordered fallback providers. */
        public Builder fallbacks(List<EmbeddingProviderConfig> fallbacks) {
            Objects.requireNonNull(fallbacks, "fallbacks");
            fallbacks.forEach(this::fallback);
            return this;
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

        /** Creates an immutable provider configuration. */
        public EmbeddingProviderConfig build() {
            return new EmbeddingProviderConfig(provider, options);
        }
    }
}
