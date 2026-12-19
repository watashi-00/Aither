package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.internal.configuration.ProviderConfiguration;
import io.aither.sdk.internal.runtime.NativeRuntimeLoader;
import io.aither.sdk.retrieval.VectorStoreConfig;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.atomic.AtomicReference;

/** Fluent configuration builder for {@link AitherRuntime}. */
public final class AitherRuntimeBuilder {
    private static final NativeRuntimeLoader.RuntimeFiles RUNTIME_FILES =
        NativeRuntimeLoader.load();
    private static final long MAX_SAFE_INTEGER = 9_007_199_254_740_991L;

    private final Map<String, Object> hostConfiguration = new LinkedHashMap<>();
    private final Map<String, AitherTool> hostTools = new LinkedHashMap<>();
    private String bootstrapPath = RUNTIME_FILES.bootstrapPath();
    private String luaPath = RUNTIME_FILES.luaPath();
    private String luaCPath = RUNTIME_FILES.luaCPath();

    AitherRuntimeBuilder() {
        hostConfiguration.put("debug", false);
        hostConfiguration.put("timeout", 90);
    }

    /** Configures the chat provider and model. */
    public AitherRuntimeBuilder chatProvider(String provider, String model) {
        return chatProvider(ChatProviderConfig.builder(provider).model(model).build());
    }

    /** Configures the chat provider with provider-specific options. */
    public AitherRuntimeBuilder chatProvider(String provider, Map<String, ?> options) {
        hostConfiguration.put("chat", providerConfiguration(provider, options));
        return this;
    }

    /** Configures the chat provider with a typed value. */
    public AitherRuntimeBuilder chatProvider(ChatProviderConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        hostConfiguration.put(
            "chat",
            providerConfiguration(configuration.provider(), configuration.options())
        );
        return this;
    }

    /**
     * Declares a named chat provider an Aitheron can select through
     * {@link AitheronConfig.Builder#provider(String)}. The configuration
     * has the same shape as the default chat provider, including
     * resilience and fallbacks. Aitherons without a provider name keep
     * using the Runtime-level chat provider.
     *
     * @param name declared provider name, unique within this Runtime
     * @param configuration provider configuration for that name
     * @return this builder
     */
    public AitherRuntimeBuilder namedChatProvider(
        String name,
        ChatProviderConfig configuration
    ) {
        Objects.requireNonNull(configuration, "configuration");
        return namedChatProvider(
            name,
            providerConfiguration(configuration.provider(), configuration.options())
        );
    }

    /** Declares a named chat provider with a provider type and model. */
    public AitherRuntimeBuilder namedChatProvider(
        String name,
        String provider,
        String model
    ) {
        return namedChatProvider(
            name, ChatProviderConfig.builder(provider).model(model).build());
    }

    /** Declares a named chat provider with provider-specific options. */
    public AitherRuntimeBuilder namedChatProvider(
        String name,
        String provider,
        Map<String, ?> options
    ) {
        return namedChatProvider(name, providerConfiguration(provider, options));
    }

    @SuppressWarnings("unchecked")
    private AitherRuntimeBuilder namedChatProvider(
        String name,
        Map<String, Object> configuration
    ) {
        if (name == null || name.isBlank() || name.length() > 64) {
            throw new IllegalArgumentException(
                "named chat provider name must be a non-blank string"
                    + " of at most 64 characters");
        }
        Map<String, Object> named = (Map<String, Object>) hostConfiguration
            .computeIfAbsent("chat_providers", key -> new LinkedHashMap<>());
        if (named.putIfAbsent(name, configuration) != null) {
            throw new IllegalArgumentException(
                "named chat provider is already declared: " + name);
        }
        return this;
    }

    /** Configures the embedding provider and model. */
    public AitherRuntimeBuilder embeddingProvider(String provider, String model) {
        return embeddingProvider(
            EmbeddingProviderConfig.builder(provider).model(model).build()
        );
    }

    /** Configures the embedding provider with provider-specific options. */
    public AitherRuntimeBuilder embeddingProvider(
        String provider,
        Map<String, ?> options
    ) {
        hostConfiguration.put("embedding", providerConfiguration(provider, options));
        return this;
    }

    /** Configures the embedding provider with a typed value. */
    public AitherRuntimeBuilder embeddingProvider(EmbeddingProviderConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        hostConfiguration.put(
            "embedding",
            providerConfiguration(configuration.provider(), configuration.options())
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
    public AitherRuntimeBuilder vectorStore(String provider, Map<String, ?> options) {
        hostConfiguration.put(
            "vector_store",
            providerConfiguration(provider, options)
        );
        return this;
    }

    /** Configures the VectorStore with a typed value. */
    public AitherRuntimeBuilder vectorStore(VectorStoreConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        hostConfiguration.put(
            "vector_store",
            providerConfiguration(configuration.provider(), configuration.options())
        );
        return this;
    }

    /**
     * Configures a host-supplied SessionStore adapter.
     *
     * @param provider adapter identifier
     * @param options adapter configuration, commonly including {@code module_path}
     * @return this builder
     */
    public AitherRuntimeBuilder sessionStore(String provider, Map<String, ?> options) {
        hostConfiguration.put(
            "session_store",
            providerConfiguration(provider, options)
        );
        return this;
    }

    /** Configures the SessionStore with a typed value. */
    public AitherRuntimeBuilder sessionStore(SessionStoreConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        hostConfiguration.put(
            "session_store",
            providerConfiguration(configuration.provider(), configuration.options())
        );
        return this;
    }

    /**
     * Enables resident Aitheron management. No Aitheron is created until
     * {@link AitherRuntime#createAitheron(AitheronConfig)} is called.
     *
     * @return this builder
     */
    public AitherRuntimeBuilder enableAitherons() {
        hostConfiguration.put("aitherons_enabled", true);
        return this;
    }

    /**
     * Sets the default token counter for Aitheron context budgets. An
     * Aitheron can override it through
     * {@link AitheronConfig.Builder#tokenCounter(TokenCounter)}.
     *
     * @param tokenCounter registered counter name or fixed byte ratio
     * @return this builder
     */
    public AitherRuntimeBuilder tokenCounter(TokenCounter tokenCounter) {
        Objects.requireNonNull(tokenCounter, "tokenCounter");
        hostConfiguration.put("token_counter", tokenCounter.toRuntimeValue());
        return this;
    }

    /**
     * Configures structured observability events, token usage
     * aggregation, and host-priced cost estimation.
     *
     * @param observability observability configuration
     * @return this builder
     */
    public AitherRuntimeBuilder observability(
        ObservabilityConfig observability
    ) {
        Objects.requireNonNull(observability, "observability");
        hostConfiguration.put("observability", observability.toRuntimeValue());
        return this;
    }

    /** Registers an application-owned tool implemented by this Java process. */
    public AitherRuntimeBuilder tool(AitherTool tool) {
        Objects.requireNonNull(tool, "tool");
        if (hostTools.putIfAbsent(tool.name(), tool) != null) {
            throw new IllegalArgumentException("Tool is already registered: " + tool.name());
        }
        hostConfiguration.remove("tools");
        List<Map<String, Object>> descriptors = new ArrayList<>();
        List<String> allowed = new ArrayList<>();
        for (AitherTool registered : hostTools.values()) {
            descriptors.add(registered.descriptorMap());
            allowed.add(registered.name());
        }
        hostConfiguration.put("tools", Map.of(
            "allow", List.copyOf(allowed),
            "host", List.copyOf(descriptors)
        ));
        return this;
    }

    /** Sets the operation timeout in seconds. */
    public AitherRuntimeBuilder timeoutSeconds(double timeout) {
        if (!Double.isFinite(timeout) || timeout <= 0) {
            throw new IllegalArgumentException("timeoutSeconds must be finite and positive");
        }
        hostConfiguration.put("timeout", timeout);
        return this;
    }

    /**
     * Sets the maximum Lua VM instructions permitted during one Runtime call.
     *
     * <p>The default is 10,000,000 instructions. Increase this limit when a
     * valid provider response, such as a large embedding vector, needs more
     * work to decode.</p>
     *
     * @param maximum positive instruction limit no greater than the largest
     *                integer exactly representable by Lua's JSON configuration
     * @return this builder
     */
    public AitherRuntimeBuilder maxInstructionsPerCall(long maximum) {
        if (maximum <= 0 || maximum > MAX_SAFE_INTEGER) {
            throw new IllegalArgumentException(
                "maxInstructionsPerCall must be a positive safe integer"
            );
        }
        hostConfiguration.put(
            "limits",
            Map.of("max_instructions_per_call", maximum)
        );
        return this;
    }

    /**
     * Sets the maximum number of tool executions in one chat tool loop.
     *
     * <p>The default is 8 steps. A chat that requests another tool after
     * the limit fails with {@code max_steps_exceeded}.</p>
     *
     * @param maxToolSteps tool step limit between 1 and 65536
     * @return this builder
     */
    public AitherRuntimeBuilder maxToolSteps(int maxToolSteps) {
        if (maxToolSteps <= 0 || maxToolSteps > 65_536) {
            throw new IllegalArgumentException(
                "maxToolSteps must be between 1 and 65536"
            );
        }
        hostConfiguration.put("max_tool_steps", maxToolSteps);
        return this;
    }

    /**
     * Sets the maximum size of one tool result sent back to the provider.
     *
     * <p>The default is 65536 bytes. Longer results are truncated to this
     * size without splitting a UTF-8 sequence.</p>
     *
     * @param maxToolResultBytes result size limit between 1 and 16777216
     * @return this builder
     */
    public AitherRuntimeBuilder maxToolResultBytes(int maxToolResultBytes) {
        if (maxToolResultBytes <= 0 || maxToolResultBytes > 16_777_216) {
            throw new IllegalArgumentException(
                "maxToolResultBytes must be between 1 and 16777216"
            );
        }
        hostConfiguration.put("max_tool_result_bytes", maxToolResultBytes);
        return this;
    }

    /**
     * Sets the overall streaming deadline; defaults to {@code timeoutSeconds}.
     *
     * @param timeout finite positive deadline in seconds
     * @return this builder
     */
    public AitherRuntimeBuilder totalTimeoutSeconds(double timeout) {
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
    public AitherRuntimeBuilder maxResidentAitherons(int maxResidentAitherons) {
        if (maxResidentAitherons <= 0) {
            throw new IllegalArgumentException("maxResidentAitherons must be positive");
        }
        hostConfiguration.put("max_resident_aitherons", maxResidentAitherons);
        return this;
    }

    /**
     * Sets the number of most recent complete chat turns retained per Aitheron.
     *
     * @param maxTurns positive history capacity in turns
     * @return this builder
     */
    public AitherRuntimeBuilder maxAitheronHistoryTurns(int maxTurns) {
        if (maxTurns <= 0) {
            throw new IllegalArgumentException("maxAitheronHistoryTurns must be positive");
        }
        hostConfiguration.put("max_aitheron_history_turns", maxTurns);
        return this;
    }

    /**
     * Configures the Runtime's bounded execution queue and worker pool.
     *
     * @param maxInFlight maximum active executions and worker concurrency ceiling
     * @param maxQueued maximum executions waiting for a worker
     * @return this builder
     */
    public AitherRuntimeBuilder concurrency(int maxInFlight, int maxQueued) {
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
    public AitherRuntimeBuilder concurrency(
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
    public AitherRuntimeBuilder concurrency(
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

    private AitherRuntimeBuilder configureConcurrency(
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
            && (workerCount <= 0 || workerCount > 256 || workerCount > maxInFlight)) {
            throw new IllegalArgumentException(
                "workerCount must be between 1 and 256 and no greater than maxInFlight"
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

    /** Enables or disables Runtime debug logging. */
    public AitherRuntimeBuilder debug(boolean debug) {
        hostConfiguration.put("debug", debug);
        return this;
    }

    /** Creates an embedded Runtime with the configured providers and limits. */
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
            long handle = AitherRuntime.executeOnOwner(
                ownerExecutor,
                ownerThread,
                () -> AitherRuntime.nativeCreate(
                    bootstrapPath,
                    luaPath,
                    luaCPath,
                    hostConfiguration
                )
            );
            return new AitherRuntime(
                handle,
                ownerExecutor,
                ownerThread,
                Boolean.TRUE.equals(hostConfiguration.get("aitherons_enabled")),
                hostConfiguration.containsKey("session_store"),
                Map.copyOf(hostTools)
            );
        } catch (RuntimeException | Error error) {
            ownerExecutor.shutdownNow();
            throw error;
        }
    }

    AitherRuntimeBuilder hostConfiguration(Map<String, ?> values) {
        hostConfiguration.putAll(values);
        return this;
    }

    AitherRuntimeBuilder runtimeBootstrap(String bootstrapPath) {
        this.bootstrapPath = bootstrapPath;
        return this;
    }

    private static Map<String, Object> providerConfiguration(
        String provider,
        Map<String, ?> options
    ) {
        ProviderConfiguration.validateName(provider);
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        if (options.containsKey("provider")) {
            throw new IllegalArgumentException(
                "provider is selected by the capability configuration method"
            );
        }

        Map<String, Object> configuration = new LinkedHashMap<>();
        configuration.putAll(options);
        configuration.put("provider", provider);
        return configuration;
    }
}
