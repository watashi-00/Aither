package io.aither.sdk;

import java.util.Map;
import java.util.Objects;

final class ProviderConfiguration {
    private ProviderConfiguration() {}

    static String validateName(String provider) {
        Objects.requireNonNull(provider, "provider");
        if (provider.isBlank()) {
            throw new IllegalArgumentException("provider must not be blank");
        }
        return provider;
    }

    static void putOption(Map<String, Object> options, String name, Object value) {
        if (name == null || name.isBlank()) {
            throw new IllegalArgumentException("Option name must not be blank");
        }
        if (name.equals("provider")) {
            throw new IllegalArgumentException(
                "provider is selected by the configuration builder"
            );
        }
        options.put(name, Objects.requireNonNull(value, "value"));
    }
}
