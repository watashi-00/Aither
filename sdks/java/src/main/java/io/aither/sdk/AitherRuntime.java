package io.aither.sdk;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;

public final class AitherRuntime implements AutoCloseable {
    private static final NativeRuntimeLoader.RuntimeFiles RUNTIME_FILES =
        NativeRuntimeLoader.load();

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

    public record AgentConfig(String name, String instructions) {
        public AgentConfig {
            Objects.requireNonNull(name, "name");
            Objects.requireNonNull(instructions, "instructions");
            if (name.isBlank()) {
                throw new IllegalArgumentException("Agent name must not be blank");
            }
        }

        public static Builder builder() {
            return new Builder();
        }

        public static final class Builder {
            private String name;
            private String instructions = "";

            private Builder() {}

            public Builder name(String name) {
                this.name = name;
                return this;
            }

            public Builder instructions(String instructions) {
                this.instructions = instructions;
                return this;
            }

            public AgentConfig build() {
                return new AgentConfig(name, instructions);
            }
        }
    }

    public record ChatUsage(Long promptTokens, Long completionTokens, Long totalTokens) {}

    public record ChatResponse(
        ChatMessage message,
        String model,
        String finishReason,
        ChatUsage usage
    ) {}

    /**
     * A streamed content delta or the final normalized chat response.
     *
     * @param type event type: {@code delta} or {@code completed}
     * @param content incremental text for {@code delta} events
     * @param response final response for {@code completed} events
     */
    public record ChatStreamEvent(String type, String content, ChatResponse response) {}

    public record Embedding(String model, List<Double> vector) {
        public Embedding {
            vector = List.copyOf(vector);
        }

        public int dimensions() {
            return vector.size();
        }
    }

    public static final class Agent implements AutoCloseable {
        private final AitherRuntime runtime;
        private final long id;
        private final AgentConfig configuration;
        private volatile boolean closed;

        private Agent(AitherRuntime runtime, long id, AgentConfig configuration) {
            this.runtime = runtime;
            this.id = id;
            this.configuration = configuration;
        }

        public String name() {
            return configuration.name();
        }

        public String instructions() {
            return configuration.instructions();
        }

        public synchronized ChatResponse chat(ChatMessage message) {
            return chat(message, Map.of());
        }

        public synchronized ChatResponse chat(
            ChatMessage message,
            Map<String, ?> options
        ) {
            ensureOpen();
            return runtime.chatAgent(id, message, options);
        }

        /**
         * Opens a pull-based stream for this Agent's next chat turn.
         *
         * @param message user message for the next turn
         * @return the stream of response events
         */
        public ChatStream chatStream(ChatMessage message) {
            return chatStream(message, Map.of());
        }

        /**
         * Opens a pull-based stream with provider-specific generation options.
         *
         * @param message user message for the next turn
         * @param options provider-specific generation options
         * @return the stream of response events
         */
        public ChatStream chatStream(
            ChatMessage message,
            Map<String, ?> options
        ) {
            ensureOpen();
            return runtime.openAgentChatStream(id, message, options);
        }

        public synchronized void clearHistory() {
            ensureOpen();
            runtime.clearAgentHistory(id);
        }

        @Override
        public void close() {
            if (closed) {
                return;
            }
            runtime.cancelAgentStreams(id);
            synchronized (this) {
                if (closed) {
                    return;
                }
                runtime.destroyAgent(id);
                closed = true;
                runtime.releaseAgentStreamTokens(id);
            }
        }

        private void ensureOpen() {
            if (closed) {
                throw new IllegalStateException("Agent has been closed");
            }
        }
    }

    public static final class Builder {
        private final Map<String, Object> hostConfiguration = new LinkedHashMap<>();
        private String bootstrapPath = RUNTIME_FILES.bootstrapPath();
        private String luaPath = RUNTIME_FILES.luaPath();
        private String luaCPath = RUNTIME_FILES.luaCPath();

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

        /**
         * Sets the overall streaming deadline; defaults to {@code timeoutSeconds}.
         *
         * @param timeout finite positive deadline in seconds
         * @return this builder
         */
        public Builder totalTimeoutSeconds(double timeout) {
            if (!Double.isFinite(timeout) || timeout <= 0) {
                throw new IllegalArgumentException(
                    "totalTimeoutSeconds must be finite and positive"
                );
            }
            hostConfiguration.put("total_timeout", timeout);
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
            return new AitherRuntime(handle);
        }

        Builder hostConfiguration(Map<String, ?> values) {
            hostConfiguration.putAll(values);
            return this;
        }

        Builder runtimeBootstrap(String bootstrapPath) {
            this.bootstrapPath = bootstrapPath;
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
    private boolean started;
    private volatile boolean closeRequested;
    private final Object streamTokenLock = new Object();
    private final Map<Long, Long> streamCancellationTokens = new LinkedHashMap<>();
    private final Set<Long> closingAgents = new HashSet<>();

    private AitherRuntime(long handle) {
        this.handle = handle;
    }

    public static Builder builder() {
        return new Builder();
    }

    public synchronized AitherRuntime start() {
        ensureOpen();
        if (started) {
            throw new IllegalStateException("Runtime has already been started");
        }
        nativeInvoke(handle, "start", new Object[0], false);
        started = true;
        return this;
    }

    public synchronized Agent createAgent(AgentConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        ensureStarted();
        Object result = invokeInternal(
            "create_agent",
            new Object[] {
                Map.of(
                    "name", configuration.name(),
                    "instructions", configuration.instructions()
                )
            },
            true
        );
        return new Agent(this, requirePositiveLong(result, "agent identifier"), configuration);
    }

    @Deprecated
    public synchronized ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, Map.of());
    }

    @Deprecated
    public synchronized ChatResponse chat(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(Objects.requireNonNull(message, "message").toMap());
        }

        return readChatResponse(
            invokeInternal("chat", new Object[] { request, options }, true)
        );
    }

    /**
     * Opens a pull-based stream for a stateless chat request.
     *
     * @param messages conversation history for the request
     * @return the stream of response events
     */
    public synchronized ChatStream chatStream(List<ChatMessage> messages) {
        return chatStream(messages, Map.of());
    }

    /**
     * Opens a pull-based stream with provider-specific generation options.
     *
     * @param messages conversation history for the request
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    public synchronized ChatStream chatStream(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(Objects.requireNonNull(message, "message").toMap());
        }
        long cancelToken = createStreamCancellationToken(0);
        try {
            Object result = invokeInternal(
                "open_chat_stream",
                new Object[] { request, withCancellationToken(options, cancelToken) },
                true
            );
            long streamId = requirePositiveLong(result, "chat stream identifier");
            return new ChatStream(this, streamId, cancelToken);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationToken(cancelToken);
            throw error;
        }
    }

    public synchronized Embedding embed(String input) {
        ensureStarted();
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
        ensureStarted();
        return invokeInternal(method, arguments, true);
    }

    @Override
    public void close() {
        cancelAllStreamTokens();
        synchronized (this) {
            if (handle == 0) {
                releaseAllStreamCancellationTokens();
                return;
            }
            long currentHandle = handle;
            handle = 0;
            boolean stopRuntime = started;
            started = false;
            try {
                if (stopRuntime) {
                    nativeInvoke(currentHandle, "stop", new Object[0], false);
                }
            } finally {
                try {
                    nativeDestroy(currentHandle);
                } finally {
                    releaseAllStreamCancellationTokens();
                }
            }
        }
    }

    private synchronized ChatResponse chatAgent(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        return readChatResponse(
            invokeInternal(
                "agent_chat",
                new Object[] { id, message.toMap(), options },
                true
            )
        );
    }

    private synchronized ChatStream openAgentChatStream(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        long cancelToken = createStreamCancellationToken(id);
        try {
            Object result = invokeInternal(
                "open_agent_chat_stream",
                new Object[] {
                    id,
                    message.toMap(),
                    withCancellationToken(options, cancelToken)
                },
                true
            );
            long streamId = requirePositiveLong(result, "Agent chat stream identifier");
            return new ChatStream(this, streamId, cancelToken);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationToken(cancelToken);
            throw error;
        }
    }

    synchronized Object nextChatStream(long id) {
        ensureStarted();
        return invokeInternal("next_chat_stream", new Object[] { id }, true);
    }

    synchronized void closeChatStream(long id, long cancelToken) {
        if (handle == 0 || closeRequested || !hasStreamCancellationToken(cancelToken)) {
            return;
        }
        ensureStarted();
        try {
            invokeInternal("close_chat_stream", new Object[] { id }, false);
        } finally {
            releaseStreamCancellationToken(cancelToken);
        }
    }

    static ChatStreamEvent readChatStreamEvent(Object value) {
        Map<?, ?> event = requireMap(value, "chat stream event");
        String type = requireString(event.get("type"), "chat stream event type");
        if (type.equals("delta")) {
            return new ChatStreamEvent(
                type,
                requireString(event.get("content"), "chat stream delta"),
                null
            );
        }
        if (type.equals("completed")) {
            return new ChatStreamEvent(
                type,
                null,
                readChatResponse(event.get("response"))
            );
        }
        throw new IllegalStateException("Unsupported chat stream event type: " + type);
    }

    private synchronized void clearAgentHistory(long id) {
        ensureStarted();
        invokeInternal("clear_agent_history", new Object[] { id }, false);
    }

    private synchronized void destroyAgent(long id) {
        if (handle == 0 || closeRequested) {
            return;
        }
        ensureStarted();
        invokeInternal("destroy_agent", new Object[] { id }, false);
    }

    private long createStreamCancellationToken(long agentId) {
        long token = nativeCreateStreamCancelToken();
        synchronized (streamTokenLock) {
            if (closeRequested || (agentId != 0 && closingAgents.contains(agentId))) {
                nativeDestroyStreamCancelToken(token);
                throw new IllegalStateException(
                    closeRequested ? "Runtime is closing" : "Agent is closing"
                );
            }
            streamCancellationTokens.put(token, agentId);
        }
        return token;
    }

    private static Map<String, Object> withCancellationToken(
        Map<String, ?> options,
        long token
    ) {
        Map<String, Object> streamOptions = new LinkedHashMap<>();
        streamOptions.putAll(options);
        streamOptions.put("_aither_cancel_token", Long.toUnsignedString(token, 16));
        return streamOptions;
    }

    void cancelStream(long token) {
        synchronized (streamTokenLock) {
            if (streamCancellationTokens.containsKey(token)) {
                nativeCancelStream(token);
            }
        }
    }

    void finishStream(long token) {
        releaseStreamCancellationToken(token);
    }

    private boolean hasStreamCancellationToken(long token) {
        synchronized (streamTokenLock) {
            return streamCancellationTokens.containsKey(token);
        }
    }

    private void releaseStreamCancellationToken(long token) {
        synchronized (streamTokenLock) {
            if (closeRequested) {
                return;
            }
            if (streamCancellationTokens.remove(token) != null) {
                nativeDestroyStreamCancelToken(token);
            }
        }
    }

    private void cancelAllStreamTokens() {
        synchronized (streamTokenLock) {
            closeRequested = true;
            for (long token : streamCancellationTokens.keySet()) {
                nativeCancelStream(token);
            }
        }
    }

    private void releaseAllStreamCancellationTokens() {
        synchronized (streamTokenLock) {
            for (long token : streamCancellationTokens.keySet()) {
                nativeDestroyStreamCancelToken(token);
            }
            streamCancellationTokens.clear();
            closingAgents.clear();
        }
    }

    private void cancelAgentStreams(long agentId) {
        synchronized (streamTokenLock) {
            closingAgents.add(agentId);
            for (Map.Entry<Long, Long> entry : streamCancellationTokens.entrySet()) {
                if (entry.getValue() == agentId) {
                    nativeCancelStream(entry.getKey());
                }
            }
        }
    }

    private void releaseAgentStreamTokens(long agentId) {
        synchronized (streamTokenLock) {
            if (!closeRequested) {
                Iterator<Map.Entry<Long, Long>> tokens =
                    streamCancellationTokens.entrySet().iterator();
                while (tokens.hasNext()) {
                    Map.Entry<Long, Long> entry = tokens.next();
                    if (entry.getValue() == agentId) {
                        nativeDestroyStreamCancelToken(entry.getKey());
                        tokens.remove();
                    }
                }
            }
            closingAgents.remove(agentId);
        }
    }

    private static ChatResponse readChatResponse(Object result) {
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

    private Object invokeInternal(String method, Object[] arguments, boolean captureResult) {
        ensureOpen();
        return nativeInvoke(handle, method, arguments, captureResult);
    }

    private void ensureOpen() {
        if (handle == 0 || closeRequested) {
            throw new IllegalStateException("Runtime has been closed");
        }
    }

    private void ensureStarted() {
        ensureOpen();
        if (!started) {
            throw new IllegalStateException("Runtime has not been started");
        }
    }

    private static long requirePositiveLong(Object value, String description) {
        if (value instanceof Number number) {
            double numericValue = number.doubleValue();
            if (Double.isFinite(numericValue)
                && numericValue > 0
                && numericValue <= Long.MAX_VALUE
                && numericValue == Math.rint(numericValue)) {
                return (long)numericValue;
            }
        }
        throw new IllegalStateException("Expected a positive integer for " + description);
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

    private static native long nativeCreate(
        String bootstrapPath,
        String luaPath,
        String luaCPath,
        Map<String, Object> hostConfiguration
    );

    private static native void nativeDestroy(long handle);

    private static native long nativeCreateStreamCancelToken();

    private static native void nativeCancelStream(long handle);

    private static native void nativeDestroyStreamCancelToken(long handle);

    private static native Object nativeInvoke(
        long handle,
        String method,
        Object[] arguments,
        boolean captureResult
    );
}
