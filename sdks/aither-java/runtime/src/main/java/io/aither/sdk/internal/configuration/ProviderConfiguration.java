package io.aither.sdk.internal.configuration;

import java.util.Map;
import java.util.Objects;

/** Internal validation helpers for typed provider configurations. */
public final class ProviderConfiguration {
    private ProviderConfiguration() {}

    public static String validateName(String provider) {
        Objects.requireNonNull(provider, "provider");
        if (provider.isBlank()) {
            throw new IllegalArgumentException("provider must not be blank");
        }
        return provider;
    }

    public static void rejectInternalOption(String name) {
        if (name.startsWith("_aither_")) {
            throw new IllegalArgumentException(
                "Option keys beginning with _aither_ are reserved for the Aither Runtime"
            );
        }
    }

    public static void rejectInternalOptions(Map<?, ?> options) {
        Objects.requireNonNull(options, "options");
        for (Object key : options.keySet()) {
            if (!(key instanceof String name)) {
                throw new IllegalArgumentException("Option names must be strings");
            }
            rejectInternalOption(name);
        }
    }

    public static void putOption(Map<String, Object> options, String name, Object value) {
        if (name == null || name.isBlank()) {
            throw new IllegalArgumentException("Option name must not be blank");
        }
        rejectInternalOption(name);
        if (name.equals("provider")) {
            throw new IllegalArgumentException(
                "provider is selected by the configuration builder"
            );
        }
        options.put(name, Objects.requireNonNull(value, "value"));
    }
}
