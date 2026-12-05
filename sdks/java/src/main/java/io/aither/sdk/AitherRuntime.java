package io.aither.sdk;

import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

public final class AitherRuntime implements AutoCloseable {
    private static final String DEFAULT_BOOTSTRAP_PATH =
        runtimePath("examples/native_shim_bootstrap.lua");
    private static final String DEFAULT_LUA_PATH =
        runtimePath("src") + "/?.lua;" + runtimePath("src") + "/?/init.lua";
    private static final String DEFAULT_LUA_CPATH =
        runtimePath("build/native/lua") + "/?" + nativeLibraryExtension();

    static {
        System.loadLibrary("aither_java");
    }

    public record ChatMessage(String role, Object content) {
        public ChatMessage {
            Objects.requireNonNull(role, "role");
            Objects.requireNonNull(content, "content");
        }

        public static ChatMessage system(String content) {
            return new ChatMessage("system", content);
        }

        public static ChatMessage user(String content) {
            return new ChatMessage("user", content);
        }

        public static ChatMessage assistant(String content) {
            return new ChatMessage("assistant", content);
        }

        public static ChatMessage tool(String content) {
            return new ChatMessage("tool", content);
        }

        private Map<String, Object> toMap() {
            return Map.of("role", role, "content", content);
        }
    }

    public record ChatUsage(Long promptTokens, Long completionTokens, Long totalTokens) {}

    public record ChatResponse(
        ChatMessage message,
        String model,
        String finishReason,
        ChatUsage usage
    ) {}

    public record Embedding(String model, List<Double> vector) {
        public Embedding {
            vector = List.copyOf(vector);
        }

        public int dimensions() {
            return vector.size();
        }
    }

    public static final class Builder {
        private final Map<String, Object> hostConfiguration = new LinkedHashMap<>();
        private String bootstrapPath = DEFAULT_BOOTSTRAP_PATH;
        private String luaPath = DEFAULT_LUA_PATH;
        private String luaCPath = DEFAULT_LUA_CPATH;

        private Builder() {
            hostConfiguration.put("max_agents", 1);
            hostConfiguration.put("debug", false);
            hostConfiguration.put("timeout", 90);
        }

        public Builder chatProvider(String provider, String model) {
            return chatProvider(provider, Map.of("model", model));
        }

        public Builder chatProvider(String provider, Map<String, ?> options) {
            hostConfiguration.put("chat", providerConfiguration(provider, options));
            return this;
        }

        public Builder embeddingProvider(String provider, String model) {
            return embeddingProvider(provider, Map.of("model", model));
        }

        public Builder embeddingProvider(String provider, Map<String, ?> options) {
            hostConfiguration.put("embedding", providerConfiguration(provider, options));
            return this;
        }

        public Builder timeoutSeconds(double timeout) {
            if (!Double.isFinite(timeout) || timeout <= 0) {
                throw new IllegalArgumentException("timeoutSeconds must be finite and positive");
            }
            hostConfiguration.put("timeout", timeout);
            return this;
        }

        public Builder maxAgents(int maxAgents) {
            if (maxAgents <= 0) {
                throw new IllegalArgumentException("maxAgents must be positive");
            }
            hostConfiguration.put("max_agents", maxAgents);
            return this;
        }

        public Builder debug(boolean debug) {
            hostConfiguration.put("debug", debug);
            return this;
        }

        public AitherRuntime build() {
            long handle = nativeCreate(
                bootstrapPath,
                luaPath,
                luaCPath,
                hostConfiguration
            );
            try {
                nativeInvoke(handle, "start", new Object[0], false);
                return new AitherRuntime(handle);
            } catch (RuntimeException | Error error) {
                nativeDestroy(handle);
                throw error;
            }
        }

        Builder hostConfiguration(Map<String, ?> values) {
            hostConfiguration.putAll(values);
            return this;
        }

        Builder runtimePaths(String bootstrapPath, String luaPath, String luaCPath) {
            this.bootstrapPath = bootstrapPath;
            this.luaPath = luaPath;
            this.luaCPath = luaCPath;
            return this;
        }

        private static Map<String, Object> providerConfiguration(
            String provider,
            Map<String, ?> options
        ) {
            Objects.requireNonNull(provider, "provider");
            Objects.requireNonNull(options, "options");
            if (provider.isBlank()) {
                throw new IllegalArgumentException("provider must not be blank");
            }
            if (options.containsKey("provider")) {
                throw new IllegalArgumentException(
                    "provider is selected by chatProvider/embeddingProvider"
                );
            }

            Map<String, Object> configuration = new LinkedHashMap<>();
            configuration.putAll(options);
            configuration.put("provider", provider);
            return configuration;
        }
    }

    private long handle;

    private AitherRuntime(long handle) {
        this.handle = handle;
    }

    public static Builder builder() {
        return new Builder();
    }

    public synchronized ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, Map.of());
    }

    public synchronized ChatResponse chat(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(Objects.requireNonNull(message, "message").toMap());
        }

        Object result = invokeInternal("chat", new Object[] { request, options }, true);
        Map<?, ?> response = requireMap(result, "chat response");
        Map<?, ?> message = requireMap(response.get("message"), "chat message");
        String role = requireString(message.get("role"), "chat message role");
        Object content = message.get("content");
        if (content == null) {
            throw new IllegalStateException("Chat response is missing message content");
        }

        Object rawUsage = response.get("usage");
        ChatUsage usage = rawUsage == null ? null : readUsage(rawUsage);
        return new ChatResponse(
            new ChatMessage(role, content),
            requireString(response.get("model"), "chat model"),
            optionalString(response.get("finish_reason"), "finish reason"),
            usage
        );
    }

    public synchronized Embedding embed(String input) {
        Objects.requireNonNull(input, "input");
        Map<?, ?> response = requireMap(
            invokeInternal("embed", new Object[] { input }, true),
            "embedding response"
        );
        Object rawVector = response.get("vector");
        if (!(rawVector instanceof List<?> values)) {
            throw new IllegalStateException("Embedding response is missing its vector");
        }

        List<Double> vector = new ArrayList<>(values.size());
        for (Object value : values) {
            if (!(value instanceof Number number)) {
                throw new IllegalStateException("Embedding vector contains a non-number value");
            }
            vector.add(number.doubleValue());
        }
        return new Embedding(
            requireString(response.get("model"), "embedding model"),
            vector
        );
    }

    public synchronized Object invoke(String method, Object... arguments) {
        Objects.requireNonNull(method, "method");
        Objects.requireNonNull(arguments, "arguments");
        if (method.equals("start") || method.equals("stop")) {
            throw new IllegalArgumentException("Runtime lifecycle is managed by the SDK");
        }
        return invokeInternal(method, arguments, true);
    }

    @Override
    public synchronized void close() {
        if (handle == 0) {
            return;
        }
        long currentHandle = handle;
        handle = 0;
        try {
            nativeInvoke(currentHandle, "stop", new Object[0], false);
        } finally {
            nativeDestroy(currentHandle);
        }
    }

    private Object invokeInternal(String method, Object[] arguments, boolean captureResult) {
        if (handle == 0) {
            throw new IllegalStateException("Runtime has been closed");
        }
        return nativeInvoke(handle, method, arguments, captureResult);
    }

    private static Map<?, ?> requireMap(Object value, String description) {
        if (value instanceof Map<?, ?> map) {
            return map;
        }
        throw new IllegalStateException("Expected a map for " + description);
    }

    private static String requireString(Object value, String description) {
        if (value instanceof String string && !string.isBlank()) {
            return string;
        }
        throw new IllegalStateException("Expected a non-empty string for " + description);
    }

    private static String optionalString(Object value, String description) {
        if (value == null) {
            return null;
        }
        if (value instanceof String string) {
            return string;
        }
        throw new IllegalStateException("Expected a string for " + description);
    }

    private static ChatUsage readUsage(Object value) {
        Map<?, ?> usage = requireMap(value, "chat usage");
        return new ChatUsage(
            optionalLong(usage.get("prompt_tokens"), "prompt token count"),
            optionalLong(usage.get("completion_tokens"), "completion token count"),
            optionalLong(usage.get("total_tokens"), "total token count")
        );
    }

    private static Long optionalLong(Object value, String description) {
        if (value == null) {
            return null;
        }
        if (value instanceof Number number) {
            double numericValue = number.doubleValue();
            if (Double.isFinite(numericValue)
                && numericValue >= 0
                && numericValue <= Long.MAX_VALUE
                && numericValue == Math.rint(numericValue)) {
                return (long)numericValue;
            }
        }
        throw new IllegalStateException("Expected a non-negative integer for " + description);
    }

    private static String runtimePath(String path) {
        return Path.of(System.getProperty("aither.home", "."), path)
            .toString()
            .replace('\\', '/');
    }

    private static String nativeLibraryExtension() {
        String operatingSystem = System.getProperty("os.name").toLowerCase();
        if (operatingSystem.contains("win")) {
            return ".dll";
        }
        if (operatingSystem.contains("mac")) {
            return ".dylib";
        }
        return ".so";
    }

    private static native long nativeCreate(
        String bootstrapPath,
        String luaPath,
        String luaCPath,
        Map<String, Object> hostConfiguration
    );

    private static native void nativeDestroy(long handle);

    private static native Object nativeInvoke(
        long handle,
        String method,
        Object[] arguments,
        boolean captureResult
    );
}
