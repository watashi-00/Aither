package io.aither.sdk.runtime;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** Arguments for a dynamically defined Lua extension operation. */
public final class ExtensionArguments {
    private final Map<String, Object> values;

    private ExtensionArguments(Map<String, Object> values) {
        this.values = Collections.unmodifiableMap(new LinkedHashMap<>(values));
    }

    /** Starts building extension arguments. */
    public static Builder builder() {
        return new Builder();
    }

    /** Creates an empty argument table for operations that take no values. */
    public static ExtensionArguments empty() {
        return builder().build();
    }

    Map<String, Object> toLuaTable() {
        return new LinkedHashMap<>(values);
    }

    /** Fluent builder for {@link ExtensionArguments}. */
    public static final class Builder {
        private final Map<String, Object> values = new LinkedHashMap<>();

        private Builder() {}

        /** Adds a value to the extension argument table. */
        public Builder put(String key, Object value) {
            Objects.requireNonNull(key, "key");
            Objects.requireNonNull(value, "value");
            if (key.isBlank()) {
                throw new IllegalArgumentException("Extension argument key must not be blank");
            }
            if (values.putIfAbsent(key, value) != null) {
                throw new IllegalArgumentException("Extension argument is already set: " + key);
            }
            return this;
        }

        /** Creates immutable extension arguments. */
        public ExtensionArguments build() {
            return new ExtensionArguments(values);
        }
    }
}
