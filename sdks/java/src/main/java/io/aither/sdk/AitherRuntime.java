package io.aither.sdk;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Executors;
import java.util.concurrent.ForkJoinPool;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

public final class AitherRuntime implements AutoCloseable {
    private static final NativeRuntimeLoader.RuntimeFiles RUNTIME_FILES =
        NativeRuntimeLoader.load();
    private static final long EXECUTION_POLL_INTERVAL_MILLIS = 10;
    private static final System.Logger LOGGER =
        System.getLogger(AitherRuntime.class.getName());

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
         * Submits this Agent's next chat turn and completes with its final response.
         * Cancelling the returned future requests cancellation of the native execution.
         *
         * @param message user message for the next turn
         * @return a future completed with the normalized chat response
         */
        public synchronized CompletableFuture<ChatResponse> chatAsync(ChatMessage message) {
            return chatAsync(message, Map.of());
        }

        /**
         * Submits this Agent's next chat turn with provider-specific options.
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
            return runtime.chatAgentAsync(id, message, options);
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
        public synchronized void close() {
            if (closed) {
                return;
            }
            runtime.cancelAgentStreams(id);
            runtime.destroyAgent(id);
            closed = true;
            runtime.releaseAgentStreamTokens(id);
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

    private volatile long handle;
    private volatile boolean started;
    private boolean starting;
    private volatile boolean closeRequested;
    private final Object lifecycleLock = new Object();
    private final ScheduledExecutorService ownerExecutor;
    private final AtomicReference<Thread> ownerThread;
    private final Object streamTokenLock = new Object();
    private final Map<Long, Long> streamCancellationTokens = new LinkedHashMap<>();
    private final Set<Long> closingAgents = new HashSet<>();
    private final Map<Long, PendingAgentChat> pendingAgentChats = new LinkedHashMap<>();
    private ScheduledFuture<?> executionPoll;
    private Future<?> closeOperation;

    private AitherRuntime(
        long handle,
        ScheduledExecutorService ownerExecutor,
        AtomicReference<Thread> ownerThread
    ) {
        this.handle = handle;
        this.ownerExecutor = ownerExecutor;
        this.ownerThread = ownerThread;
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

    public Agent createAgent(AgentConfig configuration) {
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
    public ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, Map.of());
    }

    @Deprecated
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
    public ChatStream chatStream(List<ChatMessage> messages) {
        return chatStream(messages, Map.of());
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
            long streamId = requirePositiveLong(result, "chat stream identifier");
            return new ChatStream(this, streamId, cancelToken);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationToken(cancelToken);
            throw error;
        }
    }

    public Embedding embed(String input) {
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
                        closeAsyncChatsOnOwner(currentHandle);
                        if (stopRuntime) {
                            nativeInvoke(currentHandle, "stop", new Object[0], false);
                        }
                    } finally {
                        stopExecutionPolling();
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

    private ChatResponse chatAgent(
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

    private CompletableFuture<ChatResponse> chatAgentAsync(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        CompletableFuture<ChatResponse> future = new CompletableFuture<>();
        PendingAgentChat pending = new PendingAgentChat(id, future);
        Map<String, Object> messageSnapshot = message.toMap();
        Map<String, Object> optionsSnapshot = new LinkedHashMap<>();
        optionsSnapshot.putAll(options);
        future.whenComplete((response, failure) -> {
            if (future.isCancelled()) {
                requestAgentChatCancellation(pending);
            }
        });

        synchronized (lifecycleLock) {
            try {
                ensureStarted();
                long currentHandle = handle;
                ownerExecutor.execute(() -> submitAgentChatOnOwner(
                    currentHandle,
                    pending,
                    messageSnapshot,
                    optionsSnapshot
                ));
            } catch (RuntimeException | Error error) {
                completeFutureExceptionally(future, error);
            }
        }
        return future;
    }

    private void submitAgentChatOnOwner(
        long currentHandle,
        PendingAgentChat pending,
        Map<String, Object> message,
        Map<String, Object> options
    ) {
        if (pending.future.isCancelled() || currentHandle == 0) {
            return;
        }
        try {
            Object result = nativeInvoke(
                currentHandle,
                "submit_agent_chat_stream",
                new Object[] { pending.agentId, message, options },
                true
            );
            if (result == null) {
                throw new RejectedExecutionException(
                    "Runtime did not accept the Agent chat execution"
                );
            }
            long executionId = requirePositiveLong(result, "Agent execution identifier");
            pending.executionId = executionId;
            pendingAgentChats.put(executionId, pending);
            startExecutionPolling(currentHandle);
            if (pending.cancelRequested.get()) {
                cancelAgentChatOnOwner(currentHandle, pending);
            }
        } catch (RuntimeException | Error error) {
            completeFutureExceptionally(pending.future, error);
        }
    }

    private void startExecutionPolling(long currentHandle) {
        if (executionPoll != null && !executionPoll.isDone()) {
            return;
        }
        executionPoll = ownerExecutor.scheduleWithFixedDelay(() -> {
            if (currentHandle == 0 || pendingAgentChats.isEmpty()) {
                stopExecutionPolling();
                return;
            }
            try {
                pollAgentExecutionsOnOwner(currentHandle);
            } catch (RuntimeException | Error error) {
                failPendingAgentChats(error);
                stopExecutionPolling();
            }
        }, 0, EXECUTION_POLL_INTERVAL_MILLIS, TimeUnit.MILLISECONDS);
    }

    private void pollAgentExecutionsOnOwner(long currentHandle) {
        Object result = nativeInvoke(
            currentHandle,
            "poll_executions",
            new Object[0],
            true
        );
        Map<?, ?> output = requireMap(result, "execution poll result");
        Object rawCompletions = output.get("completions");
        List<?> completions;
        if (rawCompletions instanceof List<?> values) {
            completions = values;
        } else if (rawCompletions instanceof Map<?, ?> empty && empty.isEmpty()) {
            completions = List.of();
        } else {
            throw new IllegalStateException("Execution poll result is missing completions");
        }
        for (Object rawCompletion : completions) {
            Map<?, ?> completion = requireMap(rawCompletion, "execution completion");
            long executionId = requirePositiveLong(
                completion.get("id"),
                "execution completion identifier"
            );
            PendingAgentChat pending = pendingAgentChats.remove(executionId);
            if (pending == null) {
                continue;
            }
            completeAgentChat(pending, completion);
        }
        if (pendingAgentChats.isEmpty()) {
            stopExecutionPolling();
        }
    }

    private static void completeAgentChat(
        PendingAgentChat pending,
        Map<?, ?> completion
    ) {
        String state = requireString(completion.get("state"), "execution state");
        switch (state) {
            case "SUCCEEDED" -> completeFuture(
                pending.future,
                readChatResponse(completion.get("result"))
            );
            case "CANCELLED" -> completeFutureExceptionally(
                pending.future,
                new CancellationException("Agent chat execution was cancelled")
            );
            case "TIMED_OUT" -> completeFutureExceptionally(
                pending.future,
                new TimeoutException("Agent chat execution timed out")
            );
            default -> {
                Object rawError = completion.get("error");
                String message = rawError instanceof String error && !error.isBlank()
                    ? error
                    : "Agent chat execution failed with state " + state;
                completeFutureExceptionally(
                    pending.future,
                    new IllegalStateException(message)
                );
            }
        }
    }

    private void failPendingAgentChats(Throwable failure) {
        for (PendingAgentChat pending : pendingAgentChats.values()) {
            completeFutureExceptionally(pending.future, failure);
        }
        pendingAgentChats.clear();
    }

    private void requestAgentChatCancellation(PendingAgentChat pending) {
        if (!pending.cancelRequested.compareAndSet(false, true)) {
            return;
        }
        synchronized (lifecycleLock) {
            if (handle == 0 || closeRequested) {
                return;
            }
            long currentHandle = handle;
            try {
                ownerExecutor.execute(() -> {
                    try {
                        cancelAgentChatOnOwner(currentHandle, pending);
                    } catch (RuntimeException | Error error) {
                        LOGGER.log(
                            System.Logger.Level.WARNING,
                            "Could not cancel Agent chat execution " + pending.executionId,
                            error
                        );
                    }
                });
            } catch (RejectedExecutionException error) {
                LOGGER.log(
                    System.Logger.Level.WARNING,
                    "Could not schedule Agent chat cancellation",
                    error
                );
            }
        }
    }

    private void cancelAgentChatOnOwner(long currentHandle, PendingAgentChat pending) {
        long executionId = pending.executionId;
        if (executionId == 0 || pendingAgentChats.get(executionId) != pending) {
            return;
        }
        nativeInvoke(
            currentHandle,
            "cancel_execution",
            new Object[] { executionId },
            true
        );
    }

    private void closeAsyncChatsOnOwner(long currentHandle) {
        for (PendingAgentChat pending : pendingAgentChats.values()) {
            pending.cancelRequested.set(true);
            pending.future.cancel(false);
            cancelAgentChatOnOwner(currentHandle, pending);
        }
        while (!pendingAgentChats.isEmpty()) {
            try {
                pollAgentExecutionsOnOwner(currentHandle);
                if (!pendingAgentChats.isEmpty()) {
                    Thread.sleep(EXECUTION_POLL_INTERVAL_MILLIS);
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                failPendingAgentChats(error);
                throw new IllegalStateException(
                    "Interrupted while cancelling Agent chat executions",
                    error
                );
            } catch (RuntimeException | Error error) {
                failPendingAgentChats(error);
                throw error;
            }
        }
    }

    private void stopExecutionPolling() {
        if (executionPoll != null) {
            executionPoll.cancel(false);
            executionPoll = null;
        }
    }

    private ChatStream openAgentChatStream(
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

    Object nextChatStream(long id) {
        ensureStarted();
        return invokeInternal("next_chat_stream", new Object[] { id }, true);
    }

    void closeChatStream(long id, long cancelToken) {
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

    private void clearAgentHistory(long id) {
        ensureStarted();
        invokeInternal("clear_agent_history", new Object[] { id }, false);
    }

    private void destroyAgent(long id) {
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
        if (handle == 0 || closeRequested) {
            return;
        }

        Future<?> operation;
        synchronized (lifecycleLock) {
            if (handle == 0 || closeRequested) {
                return;
            }
            long currentHandle = handle;
            operation = ownerExecutor.submit(
                () -> cancelAgentChatsOnOwner(currentHandle, agentId)
            );
        }
        awaitOperation(operation, "Could not cancel Agent chat executions");
    }

    private void cancelAgentChatsOnOwner(long currentHandle, long agentId) {
        for (PendingAgentChat pending : pendingAgentChats.values()) {
            if (pending.agentId == agentId) {
                pending.cancelRequested.set(true);
                pending.future.cancel(false);
                cancelAgentChatOnOwner(currentHandle, pending);
            }
        }
        while (hasPendingAgentChat(agentId)) {
            try {
                pollAgentExecutionsOnOwner(currentHandle);
                if (hasPendingAgentChat(agentId)) {
                    Thread.sleep(EXECUTION_POLL_INTERVAL_MILLIS);
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IllegalStateException(
                    "Interrupted while cancelling Agent chat executions",
                    error
                );
            }
        }
    }

    private boolean hasPendingAgentChat(long agentId) {
        for (PendingAgentChat pending : pendingAgentChats.values()) {
            if (pending.agentId == agentId) {
                return true;
            }
        }
        return false;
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

    private static <T> void completeFuture(CompletableFuture<T> future, T value) {
        ForkJoinPool.commonPool().execute(() -> future.complete(value));
    }

    private static void completeFutureExceptionally(
        CompletableFuture<?> future,
        Throwable failure
    ) {
        ForkJoinPool.commonPool().execute(() -> future.completeExceptionally(failure));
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

    private static final class PendingAgentChat {
        private final long agentId;
        private final CompletableFuture<ChatResponse> future;
        private final AtomicBoolean cancelRequested = new AtomicBoolean();
        private volatile long executionId;

        private PendingAgentChat(long agentId, CompletableFuture<ChatResponse> future) {
            this.agentId = agentId;
            this.future = future;
        }
    }
}
