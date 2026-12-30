package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** A tool implemented by the Java application host. */
public final class AitherTool {
    public interface Handler {
        Object handle(Map<String, Object> arguments);
    }

    public static final class Failure extends RuntimeException {
        private final String code;

        public Failure(String code, String message) {
            super(message);
            if (code == null || code.isBlank()) {
                throw new IllegalArgumentException("Failure code must not be blank");
            }
            this.code = code;
        }

        public String code() {
            return code;
        }
    }

    private final String name;
    private final String description;
    private final Map<String, Object> inputSchema;
    private final long timeoutMillis;
    private final Handler handler;

    private AitherTool(
        String name,
        String description,
        Map<String, Object> inputSchema,
        long timeoutMillis,
        Handler handler
    ) {
        this.name = name;
        this.description = description;
        this.inputSchema = Map.copyOf(inputSchema);
        this.timeoutMillis = timeoutMillis;
        this.handler = handler;
    }

    public static Builder builder(String name) {
        return new Builder(name);
    }

    public String name() {
        return name;
    }

    public Map<String, Object> descriptorMap() {
        Map<String, Object> value = new LinkedHashMap<>();
        value.put("name", name);
        if (!description.isBlank()) {
            value.put("description", description);
        }
        value.put("input_schema", inputSchema);
        value.put("timeout_ms", timeoutMillis);
        return Map.copyOf(value);
    }

    public Object execute(Map<String, Object> arguments) {
        return Objects.requireNonNull(handler, "handler").handle(arguments);
    }

    public static final class Builder {
        private final String name;
        private String description = "";
        private Map<String, Object> inputSchema = Map.of("type", "object");
        private long timeoutMillis = 30000;
        private Handler handler;

        private Builder(String name) {
            if (name == null || name.isBlank()) {
                throw new IllegalArgumentException("Tool name must not be blank");
            }
            this.name = name;
        }

        public Builder description(String description) {
            this.description = Objects.requireNonNull(description, "description");
            return this;
        }

        public Builder inputSchema(Map<String, Object> inputSchema) {
            this.inputSchema = new LinkedHashMap<>(
                Objects.requireNonNull(inputSchema, "inputSchema")
            );
            return this;
        }

        public Builder timeoutMillis(long timeoutMillis) {
            if (timeoutMillis <= 0 || timeoutMillis > 4294967295L) {
                throw new IllegalArgumentException(
                    "Tool timeoutMillis must be a positive 32-bit integer"
                );
            }
            this.timeoutMillis = timeoutMillis;
            return this;
        }

        public Builder handler(Handler handler) {
            this.handler = Objects.requireNonNull(handler, "handler");
            return this;
        }

        public AitherTool build() {
            if (handler == null) {
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, "AitherTool handler must be configured");
            }
            if (!inputSchema.containsKey("type")
                || !"object".equals(inputSchema.get("type"))) {
                throw new IllegalArgumentException(
                    "AitherTool inputSchema must have type = object"
                );
            }
            return new AitherTool(name, description, inputSchema, timeoutMillis, handler);
        }
    }
}
