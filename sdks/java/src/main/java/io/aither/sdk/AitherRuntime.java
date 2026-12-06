package io.aither.sdk;

import io.aither.sdk.internal.chat.AsyncAgentChatCoordinator;
import io.aither.sdk.internal.runtime.RuntimeValueMapper;
import io.aither.sdk.internal.stream.StreamCancellationRegistry;

import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.Callable;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.LongConsumer;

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

        Map<String, Object> toMap() {
            return Map.of("role", role, "content", content);
        }
    }

    private static void validateAitheronConfiguration(String name, String instructions) {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(instructions, "instructions");
        if (name.isBlank()) {
            throw new IllegalArgumentException("Aitheron name must not be blank");
        }
    }

    /**
     * Configuration for one resident Aitheron.
     *
     * @param name unique host-selected name for this Aitheron
     * @param instructions system instructions applied to its chat turns
     */
    public record AitheronConfig(String name, String instructions) {
        public AitheronConfig {
            validateAitheronConfiguration(name, instructions);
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

            public AitheronConfig build() {
                return new AitheronConfig(name, instructions);
            }
        }
    }

    /**
     * @deprecated Use {@link AitheronConfig}.
     */
    @Deprecated
    public record AgentConfig(String name, String instructions) {
        public AgentConfig {
            validateAitheronConfiguration(name, instructions);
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

    /** Provider-specific generation settings with a fluent Java builder. */
    public static final class ChatOptions {
        private final Map<String, Object> values;

        private ChatOptions(Map<String, Object> values) {
            this.values = Map.copyOf(values);
        }

        public static Builder builder() {
            return new Builder();
        }

        private Map<String, Object> toMap() {
            return values;
        }

        public static final class Builder {
            private final Map<String, Object> values = new LinkedHashMap<>();

            private Builder() {}

            public Builder option(String name, Object value) {
                if (name == null || name.isBlank()) {
                    throw new IllegalArgumentException("Option name must not be blank");
                }
                values.put(name, Objects.requireNonNull(value, "value"));
                return this;
            }

            public ChatOptions build() {
                return new ChatOptions(values);
            }
        }
    }

    public record Embedding(String model, List<Double> vector) {
        public Embedding {
            vector = List.copyOf(vector);
        }

        public int dimensions() {
            return vector.size();
        }
    }

    /** A document indexed by the Runtime's configured VectorStore. */
    public record Document(String id, String text, Map<String, Object> metadata) {
        public Document {
            if (id == null || id.isBlank()) {
                throw new IllegalArgumentException("Document id must not be blank");
            }
            if (text == null || text.isBlank()) {
                throw new IllegalArgumentException("Document text must not be blank");
            }
            if (metadata != null) {
                metadata = Map.copyOf(metadata);
            }
        }

        public Document(String id, String text) {
            this(id, text, null);
        }

        public static Builder builder() {
            return new Builder();
        }

        private Map<String, Object> toMap() {
            Map<String, Object> value = new LinkedHashMap<>();
            value.put("id", id);
            value.put("text", text);
            if (metadata != null) {
                value.put("metadata", metadata);
            }
            return value;
        }

        public static final class Builder {
            private String id;
            private String text;
            private final Map<String, Object> metadata = new LinkedHashMap<>();

            private Builder() {}

            public Builder id(String id) {
                this.id = id;
                return this;
            }

            public Builder text(String text) {
                this.text = text;
                return this;
            }

            public Builder metadata(String key, Object value) {
                if (key == null || key.isBlank()) {
                    throw new IllegalArgumentException("Metadata key must not be blank");
                }
                metadata.put(key, Objects.requireNonNull(value, "value"));
                return this;
            }

            public Builder metadata(Map<String, ?> values) {
                Objects.requireNonNull(values, "metadata");
                for (Map.Entry<String, ?> entry : values.entrySet()) {
                    metadata(entry.getKey(), entry.getValue());
                }
                return this;
            }

            public Document build() {
                return new Document(id, text, metadata.isEmpty() ? null : metadata);
            }
        }
    }

    /** A document returned by a VectorStore, with its adapter-defined score. */
    public record VectorSearchResult(Document document, double score) {
        public VectorSearchResult {
            Objects.requireNonNull(document, "document");
            if (!Double.isFinite(score)) {
                throw new IllegalArgumentException("Vector search score must be finite");
            }
        }
    }

    /** Typed builder for a chat provider and its provider-specific settings. */
    public static final class ChatProviderConfig {
        private final String provider;
        private final Map<String, Object> options;

        private ChatProviderConfig(String provider, Map<String, Object> options) {
            this.provider = validateProviderName(provider);
            this.options = Map.copyOf(options);
        }

        public static Builder builder(String provider) {
            return new Builder(provider);
        }

        public static final class Builder {
            private final String provider;
            private final Map<String, Object> options = new LinkedHashMap<>();

            private Builder(String provider) {
                this.provider = validateProviderName(provider);
            }

            public Builder model(String model) {
                if (model == null || model.isBlank()) {
                    throw new IllegalArgumentException("model must not be blank");
                }
                return option("model", model);
            }

            public Builder modulePath(String modulePath) {
                if (modulePath == null || modulePath.isBlank()) {
                    throw new IllegalArgumentException("modulePath must not be blank");
                }
                return option("module_path", modulePath);
            }

            public Builder modulePath(Path modulePath) {
                return modulePath(Objects.requireNonNull(modulePath, "modulePath").toString());
            }

            public Builder option(String name, Object value) {
                putProviderOption(options, name, value);
                return this;
            }

            public ChatProviderConfig build() {
                return new ChatProviderConfig(provider, options);
            }
        }
    }

    /** Typed builder for an embedding provider and its provider-specific settings. */
    public static final class EmbeddingProviderConfig {
        private final String provider;
        private final Map<String, Object> options;

        private EmbeddingProviderConfig(String provider, Map<String, Object> options) {
            this.provider = validateProviderName(provider);
            this.options = Map.copyOf(options);
        }

        public static Builder builder(String provider) {
            return new Builder(provider);
        }

        public static final class Builder {
            private final String provider;
            private final Map<String, Object> options = new LinkedHashMap<>();

            private Builder(String provider) {
                this.provider = validateProviderName(provider);
            }

            public Builder model(String model) {
                if (model == null || model.isBlank()) {
                    throw new IllegalArgumentException("model must not be blank");
                }
                return option("model", model);
            }

            public Builder modulePath(String modulePath) {
                if (modulePath == null || modulePath.isBlank()) {
                    throw new IllegalArgumentException("modulePath must not be blank");
                }
                return option("module_path", modulePath);
            }

            public Builder modulePath(Path modulePath) {
                return modulePath(Objects.requireNonNull(modulePath, "modulePath").toString());
            }

            public Builder option(String name, Object value) {
                putProviderOption(options, name, value);
                return this;
            }

            public EmbeddingProviderConfig build() {
                return new EmbeddingProviderConfig(provider, options);
            }
        }
    }

    /** Typed builder for a VectorStore adapter and its adapter-specific settings. */
    public static final class VectorStoreConfig {
        private final String provider;
        private final Map<String, Object> options;

        private VectorStoreConfig(String provider, Map<String, Object> options) {
            this.provider = validateProviderName(provider);
            this.options = Map.copyOf(options);
        }

        public static Builder builder(String provider) {
            return new Builder(provider);
        }

        public static final class Builder {
            private final String provider;
            private final Map<String, Object> options = new LinkedHashMap<>();

            private Builder(String provider) {
                this.provider = validateProviderName(provider);
            }

            public Builder modulePath(String modulePath) {
                if (modulePath == null || modulePath.isBlank()) {
                    throw new IllegalArgumentException("modulePath must not be blank");
                }
                return option("module_path", modulePath);
            }

            public Builder modulePath(Path modulePath) {
                return modulePath(Objects.requireNonNull(modulePath, "modulePath").toString());
            }

            public Builder option(String name, Object value) {
                putProviderOption(options, name, value);
                return this;
            }

            public VectorStoreConfig build() {
                return new VectorStoreConfig(provider, options);
            }
        }
    }

    private static String validateProviderName(String provider) {
        Objects.requireNonNull(provider, "provider");
        if (provider.isBlank()) {
            throw new IllegalArgumentException("provider must not be blank");
        }
        return provider;
    }

    private static void putProviderOption(
        Map<String, Object> options,
        String name,
        Object value
    ) {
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

    /**
     * Compatibility handle for an Aitheron.
     *
     * @deprecated Use {@link Aitheron}.
     */
    @Deprecated
    public static class Agent implements AutoCloseable {
        private final AitherRuntime runtime;
        private final long id;
        private final AitheronConfig configuration;
        private volatile boolean closed;

        private Agent(AitherRuntime runtime, long id, AitheronConfig configuration) {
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
            return runtime.chatAitheron(id, message, options);
        }

        public synchronized ChatResponse chatWithOptions(
            ChatMessage message,
            ChatOptions options
        ) {
            return chat(message, Objects.requireNonNull(options, "options").toMap());
        }

        /**
         * Submits this Aitheron's next chat turn and completes with its final response.
         * Cancelling the returned future requests cancellation of the native execution.
         *
         * @param message user message for the next turn
         * @return a future completed with the normalized chat response
         */
        public synchronized CompletableFuture<ChatResponse> chatAsync(ChatMessage message) {
            return chatAsync(message, Map.of());
        }

        /**
         * Submits this Aitheron's next chat turn with provider-specific options.
         *
         * @param message user message for the next turn
         * @param options provider-specific generation options
         * @return a future completed with the normalized chat response
         */
        public synchronized CompletableFuture<ChatResponse> chatAsync(
            ChatMessage message,
            Map<String, ?> options
        ) {
            ensureOpen();
            Objects.requireNonNull(message, "message");
            Objects.requireNonNull(options, "options");
            return runtime.chatAitheronAsync(id, message, options);
        }

        public synchronized CompletableFuture<ChatResponse> chatAsyncWithOptions(
            ChatMessage message,
            ChatOptions options
        ) {
            return chatAsync(message, Objects.requireNonNull(options, "options").toMap());
        }

        /**
         * Opens a pull-based stream for this Aitheron's next chat turn.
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
            return runtime.openAitheronChatStream(id, message, options);
        }

        public ChatStream chatStreamWithOptions(
            ChatMessage message,
            ChatOptions options
        ) {
            return chatStream(message, Objects.requireNonNull(options, "options").toMap());
        }

        public synchronized void clearHistory() {
            ensureOpen();
            runtime.clearAitheronHistory(id);
        }

        @Override
        public synchronized void close() {
            if (closed) {
                return;
            }
            runtime.cancelAgentStreams(id);
            runtime.destroyAitheron(id);
            closed = true;
            runtime.releaseAgentStreamTokens(id);
        }

        private void ensureOpen() {
            if (closed) {
                throw new IllegalStateException("Aitheron has been closed");
            }
        }
    }

    /** A resident logical actor with its own instructions and chat history. */
    @SuppressWarnings("deprecation")
    public static final class Aitheron extends Agent {
        private Aitheron(
            AitherRuntime runtime,
            long id,
            AitheronConfig configuration
        ) {
            super(runtime, id, configuration);
        }
    }

    public static final class Builder {
        private final Map<String, Object> hostConfiguration = new LinkedHashMap<>();
        private String bootstrapPath = RUNTIME_FILES.bootstrapPath();
        private String luaPath = RUNTIME_FILES.luaPath();
        private String luaCPath = RUNTIME_FILES.luaCPath();

        private Builder() {
            hostConfiguration.put("debug", false);
            hostConfiguration.put("timeout", 90);
        }

        public Builder chatProvider(String provider, String model) {
            return chatProvider(ChatProviderConfig.builder(provider).model(model).build());
        }

        public Builder chatProvider(String provider, Map<String, ?> options) {
            hostConfiguration.put("chat", providerConfiguration(provider, options));
            return this;
        }

        public Builder chatProvider(ChatProviderConfig configuration) {
            Objects.requireNonNull(configuration, "configuration");
            hostConfiguration.put(
                "chat",
                providerConfiguration(configuration.provider, configuration.options)
            );
            return this;
        }

        public Builder embeddingProvider(String provider, String model) {
            return embeddingProvider(
                EmbeddingProviderConfig.builder(provider).model(model).build()
            );
        }

        public Builder embeddingProvider(String provider, Map<String, ?> options) {
            hostConfiguration.put("embedding", providerConfiguration(provider, options));
            return this;
        }

        public Builder embeddingProvider(EmbeddingProviderConfig configuration) {
            Objects.requireNonNull(configuration, "configuration");
            hostConfiguration.put(
                "embedding",
                providerConfiguration(configuration.provider, configuration.options)
            );
            return this;
        }

        /**
         * Configures a host-supplied VectorStore adapter.
         *
         * @param provider adapter identifier
         * @param options adapter configuration, commonly including {@code module_path}
         * @return this builder
         */
        public Builder vectorStore(String provider, Map<String, ?> options) {
            hostConfiguration.put(
                "vector_store",
                providerConfiguration(provider, options)
            );
            return this;
        }

        public Builder vectorStore(VectorStoreConfig configuration) {
            Objects.requireNonNull(configuration, "configuration");
            hostConfiguration.put(
                "vector_store",
                providerConfiguration(configuration.provider, configuration.options)
            );
            return this;
        }

        /**
         * Enables resident Aitheron management. No Aitheron is created until
         * {@link AitherRuntime#createAitheron(AitheronConfig)} is called.
         *
         * @return this builder
         */
        public Builder enableAitherons() {
            hostConfiguration.put("aitherons_enabled", true);
            return this;
        }

        /**
         * @deprecated Use {@link #enableAitherons()}.
         */
        @Deprecated
        public Builder enableAgents() {
            return enableAitherons();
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

        /**
         * Sets the maximum number of resident logical Aitherons. Call
         * {@link #enableAitherons()} to enable Aitheron management.
         *
         * @param maxResidentAitherons positive resident Aitheron capacity
         * @return this builder
         */
        public Builder maxResidentAitherons(int maxResidentAitherons) {
            if (maxResidentAitherons <= 0) {
                throw new IllegalArgumentException("maxResidentAitherons must be positive");
            }
            hostConfiguration.put("max_resident_aitherons", maxResidentAitherons);
            return this;
        }

        /**
         * @deprecated Use {@link #maxResidentAitherons(int)}.
         */
        @Deprecated
        public Builder maxResidentAgents(int maxResidentAgents) {
            return maxResidentAitherons(maxResidentAgents);
        }

        /**
         * @deprecated Use {@link #maxResidentAitherons(int)}.
         */
        @Deprecated
        public Builder maxAgents(int maxAgents) {
            return maxResidentAitherons(maxAgents);
        }

        /**
         * Configures the Runtime's bounded execution queue and worker pool.
         *
         * @param maxInFlight maximum active executions and worker concurrency ceiling
         * @param maxQueued maximum executions waiting for a worker
         * @return this builder
         */
        public Builder concurrency(int maxInFlight, int maxQueued) {
            return configureConcurrency(maxInFlight, maxQueued, null, null);
        }

        /**
         * Configures concurrency with an explicit native worker count.
         *
         * @param maxInFlight maximum active executions
         * @param maxQueued maximum executions waiting for a worker
         * @param workerCount native worker threads, no greater than {@code maxInFlight}
         * @return this builder
         */
        public Builder concurrency(
            int maxInFlight,
            int maxQueued,
            int workerCount
        ) {
            return configureConcurrency(maxInFlight, maxQueued, workerCount, null);
        }

        /**
         * Configures concurrency and the native pending-event limit.
         *
         * @param maxInFlight maximum active executions
         * @param maxQueued maximum executions waiting for a worker
         * @param workerCount native worker threads, no greater than {@code maxInFlight}
         * @param maxPendingEvents maximum buffered execution events
         * @return this builder
         */
        public Builder concurrency(
            int maxInFlight,
            int maxQueued,
            int workerCount,
            int maxPendingEvents
        ) {
            return configureConcurrency(
                maxInFlight,
                maxQueued,
                workerCount,
                maxPendingEvents
            );
        }

        private Builder configureConcurrency(
            int maxInFlight,
            int maxQueued,
            Integer workerCount,
            Integer maxPendingEvents
        ) {
            if (maxInFlight <= 0 || maxInFlight > 65_536) {
                throw new IllegalArgumentException(
                    "maxInFlight must be between 1 and 65536"
                );
            }
            if (maxQueued < 0 || maxQueued > 65_536 - maxInFlight) {
                throw new IllegalArgumentException(
                    "maxQueued must be non-negative and maxInFlight + maxQueued "
                        + "must not exceed 65536"
                );
            }
            if (workerCount != null
                && (workerCount <= 0 || workerCount > 64 || workerCount > maxInFlight)) {
                throw new IllegalArgumentException(
                    "workerCount must be between 1 and 64 and no greater than maxInFlight"
                );
            }
            if (maxPendingEvents != null
                && (maxPendingEvents <= 0 || maxPendingEvents > 65_536)) {
                throw new IllegalArgumentException(
                    "maxPendingEvents must be between 1 and 65536"
                );
            }

            Map<String, Object> configuration = new LinkedHashMap<>();
            configuration.put("max_in_flight", maxInFlight);
            configuration.put("max_queued", maxQueued);
            if (workerCount != null) {
                configuration.put("worker_count", workerCount);
            }
            if (maxPendingEvents != null) {
                configuration.put("max_pending_events", maxPendingEvents);
            }
            hostConfiguration.put("concurrency", configuration);
            return this;
        }

        public Builder debug(boolean debug) {
            hostConfiguration.put("debug", debug);
            return this;
        }

        public AitherRuntime build() {
            AtomicReference<Thread> ownerThread = new AtomicReference<>();
            ThreadFactory threadFactory = task -> {
                Thread thread = new Thread(task, "aither-lua-owner");
                thread.setDaemon(true);
                ownerThread.set(thread);
                return thread;
            };
            ScheduledExecutorService ownerExecutor =
                Executors.newSingleThreadScheduledExecutor(threadFactory);
            try {
                long handle = executeOnOwner(
                    ownerExecutor,
                    ownerThread,
                    () -> nativeCreate(
                        bootstrapPath,
                        luaPath,
                        luaCPath,
                        hostConfiguration
                    )
                );
                return new AitherRuntime(handle, ownerExecutor, ownerThread);
            } catch (RuntimeException | Error error) {
                ownerExecutor.shutdownNow();
                throw error;
            }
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
            validateProviderName(provider);
            Objects.requireNonNull(options, "options");
            if (options.containsKey("provider")) {
                throw new IllegalArgumentException(
                    "provider is selected by chatProvider/embeddingProvider/vectorStore"
                );
            }

            Map<String, Object> configuration = new LinkedHashMap<>();
            configuration.putAll(options);
            configuration.put("provider", provider);
            return configuration;
        }
    }

    private volatile long handle;
    private volatile boolean started;
    private boolean starting;
    private volatile boolean closeRequested;
    private final Object lifecycleLock = new Object();
    private final ScheduledExecutorService ownerExecutor;
    private final AtomicReference<Thread> ownerThread;
    private final StreamCancellationRegistry streamCancellation;
    private final AsyncAgentChatCoordinator asyncAgentChats;
    private Future<?> closeOperation;

    private AitherRuntime(
        long handle,
        ScheduledExecutorService ownerExecutor,
        AtomicReference<Thread> ownerThread
    ) {
        this.handle = handle;
        this.ownerExecutor = ownerExecutor;
        this.ownerThread = ownerThread;
        this.streamCancellation = new StreamCancellationRegistry(
            AitherRuntime::nativeCreateStreamCancelToken,
            AitherRuntime::nativeCancelStream,
            AitherRuntime::nativeDestroyStreamCancelToken
        );
        this.asyncAgentChats = new AsyncAgentChatCoordinator(
            new AsyncAgentChatCoordinator.RuntimeAccess() {
                @Override
                public boolean enqueue(boolean requireStarted, LongConsumer operation) {
                    return enqueueOnOwner(requireStarted, operation);
                }

                @Override
                public boolean run(boolean requireStarted, LongConsumer operation) {
                    return runOnOwner(requireStarted, operation);
                }

                @Override
                public Object invoke(
                    long currentHandle,
                    String method,
                    Object[] arguments,
                    boolean captureResult
                ) {
                    return invokeOnOwner(currentHandle, method, arguments, captureResult);
                }

                @Override
                public java.util.concurrent.ScheduledFuture<?> schedulePoll(Runnable poll) {
                    return ownerExecutor.scheduleWithFixedDelay(
                        poll,
                        0,
                        10,
                        TimeUnit.MILLISECONDS
                    );
                }
            }
        );
    }

    public static Builder builder() {
        return new Builder();
    }

    public AitherRuntime start() {
        Future<Object> operation;
        long currentHandle;
        synchronized (lifecycleLock) {
            ensureOpen();
            if (started || starting) {
                throw new IllegalStateException("Runtime has already been started");
            }
            starting = true;
            currentHandle = handle;
            operation = ownerExecutor.submit(
                () -> nativeInvoke(currentHandle, "start", new Object[0], false)
            );
        }
        try {
            awaitOperation(operation, "Could not start the Aither Runtime");
        } catch (RuntimeException | Error error) {
            synchronized (lifecycleLock) {
                if (operation.isDone()) {
                    starting = false;
                }
            }
            throw error;
        }
        synchronized (lifecycleLock) {
            starting = false;
            if (handle != currentHandle || closeRequested) {
                throw new IllegalStateException("Runtime was closed while starting");
            }
            started = true;
        }
        return this;
    }

    public Aitheron createAitheron(AitheronConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        ensureStarted();
        Object result = invokeInternal(
            "create_aitheron",
            new Object[] {
                Map.of(
                    "name", configuration.name(),
                    "instructions", configuration.instructions()
                )
            },
            true
        );
        return new Aitheron(
            this,
            RuntimeValueMapper.requirePositiveLong(result, "Aitheron identifier"),
            configuration
        );
    }

    /**
     * @deprecated Use {@link #createAitheron(AitheronConfig)}.
     */
    @Deprecated
    public Agent createAgent(AgentConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        return createAitheron(
            new AitheronConfig(configuration.name(), configuration.instructions())
        );
    }

    /**
     * Sends a stateless chat request using the conversation history supplied
     * by the host. This does not create an Agent or retain conversation state.
     *
     * @param messages conversation history for this request
     * @return the normalized chat response
     */
    public ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, Map.of());
    }

    /**
     * Sends a stateless chat request with fluent provider-specific options.
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return the normalized chat response
     */
    public ChatResponse chatWithOptions(
        List<ChatMessage> messages,
        ChatOptions options
    ) {
        return chat(messages, Objects.requireNonNull(options, "options").toMap());
    }

    /**
     * Sends a stateless chat request with provider-specific generation options.
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return the normalized chat response
     */
    public ChatResponse chat(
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

        return RuntimeValueMapper.readChatResponse(
            invokeInternal("chat", new Object[] { request, options }, true)
        );
    }

    /**
     * Opens a pull-based stream for a stateless chat request.
     *
     * @param messages conversation history for the request
     * @return the stream of response events
     */
    public ChatStream chatStream(List<ChatMessage> messages) {
        return chatStream(messages, Map.of());
    }

    /**
     * Opens a pull-based stream using fluent provider-specific options.
     *
     * @param messages conversation history for the request
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    public ChatStream chatStreamWithOptions(
        List<ChatMessage> messages,
        ChatOptions options
    ) {
        return chatStream(messages, Objects.requireNonNull(options, "options").toMap());
    }

    /**
     * Opens a pull-based stream with provider-specific generation options.
     *
     * @param messages conversation history for the request
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    public ChatStream chatStream(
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
            long streamId = RuntimeValueMapper.requirePositiveLong(
                result,
                "chat stream identifier"
            );
            return new ChatStream(this, streamId, cancelToken);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationToken(cancelToken);
            throw error;
        }
    }

    public Embedding embed(String input) {
        ensureStarted();
        Objects.requireNonNull(input, "input");
        return RuntimeValueMapper.readEmbedding(
            invokeInternal("embed", new Object[] { input }, true)
        );
    }

    /**
     * Generates embeddings for multiple inputs, preserving their order.
     *
     * @param inputs texts to embed
     * @return immutable embeddings in input order
     */
    public List<Embedding> embedMany(List<String> inputs) {
        ensureStarted();
        Objects.requireNonNull(inputs, "inputs");
        List<String> request = List.copyOf(inputs);
        if (request.isEmpty()) {
            return List.of();
        }
        return RuntimeValueMapper.readEmbeddings(
            invokeInternal("embed_many", new Object[] { request }, true)
        );
    }

    /**
     * Embeds and indexes documents using the configured VectorStore.
     *
     * @param documents documents to index
     * @return number of indexed documents
     */
    public int indexDocuments(List<Document> documents) {
        ensureStarted();
        Objects.requireNonNull(documents, "documents");
        List<Document> request = List.copyOf(documents);
        List<Map<String, Object>> values = new ArrayList<>(request.size());
        for (Document document : request) {
            values.add(document.toMap());
        }

        long count = RuntimeValueMapper.requireNonNegativeLong(
            invokeInternal("index_documents", new Object[] { values }, true),
            "indexed document count"
        );
        if (count > Integer.MAX_VALUE) {
            throw new IllegalStateException("Indexed document count exceeds Java list limits");
        }
        return (int)count;
    }

    /**
     * Embeds a query and retrieves VectorStore results in adapter ranking order.
     *
     * @param query non-empty query text
     * @param limit positive maximum number of results
     * @return immutable search results in relevance order
     */
    public List<VectorSearchResult> retrieve(String query, int limit) {
        ensureStarted();
        Objects.requireNonNull(query, "query");
        if (query.isBlank()) {
            throw new IllegalArgumentException("query must not be blank");
        }
        if (limit <= 0) {
            throw new IllegalArgumentException("limit must be positive");
        }
        return RuntimeValueMapper.readVectorSearchResults(
            invokeInternal("retrieve", new Object[] { query, Map.of("limit", limit) }, true)
        );
    }

    public Object invoke(String method, Object... arguments) {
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
        Future<?> operation;
        synchronized (lifecycleLock) {
            if (closeOperation != null) {
                operation = closeOperation;
            } else if (handle == 0) {
                releaseAllStreamCancellationTokens();
                return;
            } else {
                long currentHandle = handle;
                boolean stopRuntime = started || starting;
                handle = 0;
                started = false;
                starting = false;
                closeOperation = ownerExecutor.submit(() -> {
                    try {
                        asyncAgentChats.cancelAllOnOwner(currentHandle);
                        if (stopRuntime) {
                            nativeInvoke(currentHandle, "stop", new Object[0], false);
                        }
                    } finally {
                        nativeDestroy(currentHandle);
                    }
                });
                operation = closeOperation;
            }
        }
        try {
            awaitOperation(operation, "Could not close the Aither Runtime");
        } finally {
            ownerExecutor.shutdown();
            releaseAllStreamCancellationTokens();
        }
    }

    private ChatResponse chatAitheron(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        return RuntimeValueMapper.readChatResponse(
            invokeInternal(
                "aitheron_chat",
                new Object[] { id, message.toMap(), options },
                true
            )
        );
    }

    private CompletableFuture<ChatResponse> chatAitheronAsync(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        return asyncAgentChats.submit(id, message.toMap(), options);
    }

    private ChatStream openAitheronChatStream(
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
                "open_aitheron_chat_stream",
                new Object[] {
                    id,
                    message.toMap(),
                    withCancellationToken(options, cancelToken)
                },
                true
            );
            long streamId = RuntimeValueMapper.requirePositiveLong(
                result,
                "Aitheron chat stream identifier"
            );
            return new ChatStream(this, streamId, cancelToken);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationToken(cancelToken);
            throw error;
        }
    }

    Object nextChatStream(long id) {
        ensureStarted();
        return invokeInternal("next_chat_stream", new Object[] { id }, true);
    }

    void closeChatStream(long id, long cancelToken) {
        if (handle == 0 || closeRequested || !streamCancellation.contains(cancelToken)) {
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
        return RuntimeValueMapper.readChatStreamEvent(value);
    }

    private void clearAitheronHistory(long id) {
        ensureStarted();
        invokeInternal("clear_aitheron_history", new Object[] { id }, false);
    }

    private void destroyAitheron(long id) {
        if (handle == 0 || closeRequested) {
            return;
        }
        ensureStarted();
        invokeInternal("destroy_aitheron", new Object[] { id }, false);
    }

    private long createStreamCancellationToken(long agentId) {
        return streamCancellation.create(agentId);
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
        streamCancellation.cancel(token);
    }

    void finishStream(long token) {
        releaseStreamCancellationToken(token);
    }

    private void releaseStreamCancellationToken(long token) {
        streamCancellation.finish(token);
    }

    private void cancelAllStreamTokens() {
        streamCancellation.cancelAll(() -> closeRequested = true);
    }

    private void releaseAllStreamCancellationTokens() {
        streamCancellation.releaseAll();
    }

    private void cancelAgentStreams(long agentId) {
        streamCancellation.cancelAgent(agentId);
        asyncAgentChats.cancelAgent(agentId);
    }

    private void releaseAgentStreamTokens(long agentId) {
        streamCancellation.releaseAgent(agentId);
    }

    private boolean enqueueOnOwner(boolean requireStarted, LongConsumer operation) {
        long currentHandle;
        boolean runDirectly;
        synchronized (lifecycleLock) {
            if (requireStarted) {
                ensureStarted();
            } else if (handle == 0 || closeRequested) {
                return false;
            }
            currentHandle = handle;
            runDirectly = Thread.currentThread() == ownerThread.get();
            if (!runDirectly) {
                ownerExecutor.execute(() -> operation.accept(currentHandle));
            }
        }
        if (runDirectly) {
            operation.accept(currentHandle);
        }
        return true;
    }

    private boolean runOnOwner(boolean requireStarted, LongConsumer operation) {
        Future<?> queuedOperation = null;
        long currentHandle;
        synchronized (lifecycleLock) {
            if (requireStarted) {
                ensureStarted();
            } else if (handle == 0 || closeRequested) {
                return false;
            }
            currentHandle = handle;
            if (Thread.currentThread() != ownerThread.get()) {
                queuedOperation = ownerExecutor.submit(
                    () -> operation.accept(currentHandle)
                );
            }
        }
        if (queuedOperation == null) {
            operation.accept(currentHandle);
        } else {
            awaitOperation(queuedOperation, "Could not run on the Lua owner thread");
        }
        return true;
    }

    private Object invokeOnOwner(
        long currentHandle,
        String method,
        Object[] arguments,
        boolean captureResult
    ) {
        if (Thread.currentThread() != ownerThread.get()) {
            throw new IllegalStateException("Runtime invocation must run on its owner thread");
        }
        return nativeInvoke(currentHandle, method, arguments, captureResult);
    }

    private Object invokeInternal(String method, Object[] arguments, boolean captureResult) {
        Future<Object> operation;
        synchronized (lifecycleLock) {
            ensureOpen();
            long currentHandle = handle;
            if (Thread.currentThread() == ownerThread.get()) {
                return nativeInvoke(currentHandle, method, arguments, captureResult);
            }
            operation = ownerExecutor.submit(
                () -> nativeInvoke(currentHandle, method, arguments, captureResult)
            );
        }
        return awaitOperation(operation, "Could not invoke Runtime method " + method);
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

    private static <T> T executeOnOwner(
        ScheduledExecutorService executor,
        AtomicReference<Thread> ownerThread,
        Callable<T> operation
    ) {
        if (Thread.currentThread() == ownerThread.get()) {
            try {
                return operation.call();
            } catch (RuntimeException | Error error) {
                throw error;
            } catch (Exception error) {
                throw new IllegalStateException("Could not run on the Lua owner thread", error);
            }
        }
        return awaitOperation(
            executor.submit(operation),
            "Could not run on the Lua owner thread"
        );
    }

    private static <T> T awaitOperation(Future<T> operation, String message) {
        try {
            return operation.get();
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException(message, error);
        } catch (ExecutionException error) {
            Throwable cause = error.getCause();
            if (cause instanceof RuntimeException runtimeError) {
                throw runtimeError;
            }
            if (cause instanceof Error fatalError) {
                throw fatalError;
            }
            throw new IllegalStateException(message, cause);
        }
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
