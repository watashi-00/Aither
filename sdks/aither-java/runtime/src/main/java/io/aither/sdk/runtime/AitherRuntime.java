package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.chat.ContentPart;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.internal.chat.AsyncAgentChatCoordinator;
import io.aither.sdk.internal.configuration.ProviderConfiguration;
import io.aither.sdk.internal.runtime.ProviderConnectionErrors;
import io.aither.sdk.internal.runtime.RuntimeValueMapper;
import io.aither.sdk.internal.stream.StreamCancellationRegistry;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.EmbeddingIndexStatus;
import io.aither.sdk.retrieval.EmbeddingMigrationOptions;
import io.aither.sdk.retrieval.IndexDocumentsOptions;
import io.aither.sdk.retrieval.PruneTombstonesOptions;
import io.aither.sdk.retrieval.PruneTombstonesResult;
import io.aither.sdk.retrieval.ReindexEmbeddingsResult;
import io.aither.sdk.retrieval.RetrieveOptions;
import io.aither.sdk.retrieval.VectorSearchResult;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;
import java.util.function.LongConsumer;
import org.jspecify.annotations.Nullable;

/**
 * Synchronous handle for an embedded Aither Runtime and its native resources.
 *
 * <p>Chat, embedding, indexing, and retrieval methods block until their
 * operation completes. Chat streams are pull-based and may block while reading.</p>
 */
public final class AitherRuntime implements AutoCloseable {
    private volatile long handle;
    private volatile boolean started;
    private boolean starting;
    private volatile boolean closeRequested;
    private final Object lifecycleLock = new Object();
    private final ScheduledExecutorService ownerExecutor;
    private final AtomicReference<Thread> ownerThread;
    private final StreamCancellationRegistry streamCancellation;
    private final AsyncAgentChatCoordinator asyncAgentChats;
    private final boolean aitheronsEnabled;
    private final boolean sessionStoreConfigured;
    private final Map<String, AitherTool> hostTools;
    private final List<String> providerEndpoints;
    private final List<Consumer<ObservabilityEvent>> eventListeners =
        new CopyOnWriteArrayList<>();
    private final AtomicBoolean drainingEvents = new AtomicBoolean();
    /**
     * Owner-thread operations submitted from other threads and not yet
     * started. The async chat wait loop reads it between bounded wait
     * slices: while no owner work is queued, slices continue inside the
     * same owner task instead of round-tripping through the executor
     * queue; as soon as work is queued, the loop requeues at the tail
     * so submissions, cancellations and shutdown run before the next
     * slice, keeping their delay bounded by one slice.
     */
    private final java.util.concurrent.atomic.AtomicInteger queuedOwnerWork =
        new java.util.concurrent.atomic.AtomicInteger();
    private static final Set<String> EXTENSION_DISPATCH_METHODS =
        Set.of(
            "load_extension",
            "load_extensions",
            "read_extension_declaration",
            "invoke_extension",
            "invoke_declared_extension",
            "invoke_undeclared_extension",
            "invoke_extension_capability",
            "invoke_undeclared_extension_capability");

    private final Map<String, ExtensionInterfaces.Identity>
        extensionIdentities = new java.util.concurrent.ConcurrentHashMap<>();
    private Future<?> closeOperation;

    AitherRuntime(
        long handle,
        ScheduledExecutorService ownerExecutor,
        AtomicReference<Thread> ownerThread,
        boolean aitheronsEnabled,
        boolean sessionStoreConfigured,
        Map<String, AitherTool> hostTools,
        List<String> providerEndpoints
    ) {
        this.handle = handle;
        this.ownerExecutor = ownerExecutor;
        this.ownerThread = ownerThread;
        this.aitheronsEnabled = aitheronsEnabled;
        this.sessionStoreConfigured = sessionStoreConfigured;
        this.hostTools = Map.copyOf(hostTools);
        this.providerEndpoints = List.copyOf(providerEndpoints);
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
                public Runnable schedulePoll(java.util.function.BooleanSupplier poll) {
                    // One owner task drives the bounded wait slices back
                    // to back while no other owner work is queued: each
                    // slice parks in the host-projected wait until an
                    // event or its timeout, so empty slices cost no
                    // executor round-trip and no fixed delay. When owner
                    // work is queued during a slice, the loop requeues
                    // at the tail of the owner queue so that work runs
                    // before the next slice, which keeps submission,
                    // cancellation and shutdown delay bounded by one
                    // slice. A slice that returns empty without parking
                    // (deadline reached with progress needing an owner
                    // call) keeps a 1 ms delay so the loop cannot spin.
                    java.util.concurrent.atomic.AtomicBoolean active =
                        new java.util.concurrent.atomic.AtomicBoolean(true);
                    Runnable[] loop = new Runnable[1];
                    loop[0] = () -> {
                        while (active.get()) {
                            long sliceStarted = System.nanoTime();
                            boolean delivered = poll.getAsBoolean();
                            if (!active.get()) {
                                return;
                            }
                            boolean parked = System.nanoTime() - sliceStarted
                                >= java.util.concurrent.TimeUnit.MILLISECONDS
                                    .toNanos(1);
                            if (delivered || parked) {
                                if (queuedOwnerWork.get() == 0) {
                                    continue;
                                }
                            }
                            try {
                                if (parked || delivered) {
                                    ownerExecutor.execute(loop[0]);
                                } else {
                                    ownerExecutor.schedule(
                                        loop[0], 1, TimeUnit.MILLISECONDS);
                                }
                            } catch (java.util.concurrent.RejectedExecutionException e) {
                                // Owner executor is shutting down; polling ends.
                                active.set(false);
                            }
                            return;
                        }
                    };
                    ownerExecutor.execute(loop[0]);
                    return () -> active.set(false);
                }
            }
        );
    }

    /** Starts a builder for the embedded Runtime. */
    public static AitherRuntimeBuilder builder() {
        return new AitherRuntimeBuilder();
    }

    /** Returns whether the Lua Runtime has been started. */
    public boolean isStarted() {
        return started;
    }

    /** Returns whether this Runtime has been closed or is closing. */
    public boolean isClosed() {
        return handle == 0 || closeRequested;
    }

    /** Starts the Lua Runtime and its configured providers. */
    public AitherRuntime start() {
        Future<Object> operation;
        long currentHandle;
        synchronized (lifecycleLock) {
            ensureOpen();
            if (started || starting) {
                throw new AitherException(
                    AitherErrorCode.RUNTIME_ALREADY_STARTED, "Runtime has already been started");
            }
            starting = true;
            currentHandle = handle;
            operation = submitOwnerWork(
                () -> nativeInvoke(currentHandle, "start", new Object[0], false)
            );
        }
        try {
            awaitOperation(operation, "Could not start the Aither Runtime");
        } catch (RuntimeException error) {
            synchronized (lifecycleLock) {
                if (operation.isDone()) {
                    starting = false;
                }
            }
            throw ProviderConnectionErrors.enrich(error, providerEndpoints);
        } catch (Error error) {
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
                throw new AitherException(
                    AitherErrorCode.RUNTIME_CLOSED, "Runtime was closed while starting");
            }
            started = true;
        }
        return this;
    }

    /** Creates a resident Aitheron with independent chat history. */
    public Aitheron createAitheron(AitheronConfig configuration) {
        Objects.requireNonNull(configuration, "configuration");
        ensureStarted();
        if (aitheronsEnabled
            && sessionStoreConfigured
            && configuration.sessionId() == null) {
            throw new IllegalArgumentException(
                "Aitheron requires a sessionId when a SessionStore is configured"
            );
        }
        Map<String, Object> aitheronConfiguration = new LinkedHashMap<>();
        aitheronConfiguration.put("name", configuration.name());
        aitheronConfiguration.put("instructions", configuration.instructions());
        if (configuration.sessionId() != null) {
            aitheronConfiguration.put("session_id", configuration.sessionId());
        }
        if (configuration.provider() != null) {
            aitheronConfiguration.put("provider", configuration.provider());
        }
        if (configuration.providerOptions() != null) {
            aitheronConfiguration.put("provider_options", configuration.providerOptions());
        }
        if (configuration.tools() != null) {
            aitheronConfiguration.put("tools", configuration.tools());
        }
        if (configuration.contextBudget() != null) {
            aitheronConfiguration.put("context_budget", configuration.contextBudget());
        }
        if (configuration.tokenCounter() != null) {
            aitheronConfiguration.put(
                "token_counter",
                configuration.tokenCounter().toRuntimeValue()
            );
        }
        if (configuration.compaction() != null) {
            aitheronConfiguration.put(
                "compaction",
                configuration.compaction().toRuntimeValue()
            );
        }
        if (configuration.memory() != null) {
            aitheronConfiguration.put(
                "memory",
                configuration.memory().toRuntimeValue()
            );
        }
        Object result = invokeInternal(
            "create_aitheron",
            new Object[] { aitheronConfiguration },
            true
        );
        return new Aitheron(
            this,
            RuntimeValueMapper.requirePositiveLong(result, "Aitheron identifier"),
            configuration
        );
    }

    /**
     * Sends a stateless chat request using the conversation history supplied
     * by the host. This does not create an Aitheron or retain conversation state.
     *
     * @param messages conversation history for this request
     * @return the normalized chat response
     */
    public ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, ChatOptions.builder().build());
    }

    /**
     * Sends a stateless chat request with provider-specific options.
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return the normalized chat response
     */
    public ChatResponse chat(
        List<ChatMessage> messages,
        ChatOptions options
    ) {
        return chatInternal(messages, Objects.requireNonNull(options, "options").asMap());
    }

    /**
     * Sends a stateless chat request with provider-specific generation options.
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return the normalized chat response
     */
    private ChatResponse chatInternal(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        if (!hostTools.isEmpty()) {
            try (ChatStream stream = chatStreamInternal(messages, options)) {
                while (stream.hasNext()) {
                    ChatStreamEvent event = stream.next();
                    if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                        return event.response();
                    }
                }
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither chat stream ended without a completion event"
                );
            }
        }
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(chatMessageMap(Objects.requireNonNull(message, "message")));
        }

        return RuntimeValueMapper.readChatResponse(
            invokeCancellable(
                "chat", new Object[] { request, options }, 1, 0)
        );
    }

    /**
     * Opens a pull-based stream for a stateless chat request.
     *
     * @param messages conversation history for the request
     * @return the stream of response events
     */
    public ChatStream chatStream(List<ChatMessage> messages) {
        return chatStream(messages, ChatOptions.builder().build());
    }

    /**
     * Opens a pull-based stream using provider-specific options.
     *
     * @param messages conversation history for the request
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    public ChatStream chatStream(
        List<ChatMessage> messages,
        ChatOptions options
    ) {
        return chatStreamInternal(messages, Objects.requireNonNull(options, "options").asMap());
    }

    /**
     * Opens a pull-based stream with provider-specific generation options.
     *
     * @param messages conversation history for the request
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    private ChatStream chatStreamInternal(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        ensureStarted();
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(chatMessageMap(Objects.requireNonNull(message, "message")));
        }
        long cancelToken = createStreamCancellationToken(0);
        try {
            registerStreamCancellationToken(cancelToken);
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
            releaseStreamCancellationTokenAfterFailure(cancelToken, error);
            throw error;
        }
    }

    /**
     * Runs a bounded agent loop to its stop reason.
     *
     * <p>The result always returns for provider, tool, approval, budget,
     * and deadline stops; it throws only for invalid options or Runtime
     * misuse. Host tool batches execute in parallel and tool result
     * order stays deterministic.</p>
     *
     * @param messages conversation history for the run
     * @param options bounded agent run policy
     * @return the terminal run result
     */
    public AgentRunResult runAgent(
        List<ChatMessage> messages,
        AgentRunOptions options
    ) {
        try (AgentStream stream = agentStream(messages, options)) {
            while (stream.hasNext()) {
                AgentEvent event = stream.next();
                if (event.type() == AgentEvent.Type.COMPLETED
                    || event.type() == AgentEvent.Type.STOPPED) {
                    return event.result();
                }
            }
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither agent stream ended without a terminal event");
        }
    }

    /** Runs a bounded agent loop with default options. */
    public AgentRunResult runAgent(List<ChatMessage> messages) {
        return runAgent(messages, AgentRunOptions.defaults());
    }

    /**
     * Opens a pull-based stream of agent step events.
     *
     * @param messages conversation history for the run
     * @param options bounded agent run policy
     * @return the stream of step events
     */
    public AgentStream agentStream(
        List<ChatMessage> messages,
        AgentRunOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        List<Map<String, Object>> request = new ArrayList<>(messages.size());
        for (ChatMessage message : messages) {
            request.add(chatMessageMap(Objects.requireNonNull(message, "message")));
        }
        long cancelToken = createStreamCancellationToken(0);
        try {
            registerStreamCancellationToken(cancelToken);
            Object result = invokeInternal(
                "open_agent_stream",
                new Object[] {
                    request,
                    withCancellationToken(options.toRuntimeOptions(), cancelToken)
                },
                true
            );
            long streamId = RuntimeValueMapper.requirePositiveLong(
                result,
                "agent stream identifier"
            );
            return new AgentStream(this, streamId, cancelToken, options);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationTokenAfterFailure(cancelToken, error);
            throw error;
        }
    }

    /**
     * Generates one embedding for the given text. Closing the Runtime
     * from another thread cancels the in-flight provider call.
     */
    public Embedding embed(String input) {
        ensureStarted();
        Objects.requireNonNull(input, "input");
        return RuntimeValueMapper.readEmbedding(
            invokeCancellable(
                "embed", new Object[] { input, Map.of() }, 1, 0)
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
            invokeCancellable(
                "embed_many", new Object[] { request, Map.of() }, 1, 0)
        );
    }

    /**
     * Embeds and indexes documents using the configured VectorStore.
     *
     * @param documents documents to index
     * @return number of indexed documents
     */
    public int indexDocuments(List<Document> documents) {
        return indexDocuments(documents, IndexDocumentsOptions.defaults());
    }

    /**
     * Embeds and indexes documents using the configured VectorStore,
     * optionally splitting each document into chunks first.
     *
     * <p>With chunking enabled, the returned count is the number of
     * indexed chunks, which is at least the number of documents. See
     * {@link IndexDocumentsOptions} for batching and failure semantics.</p>
     *
     * @param documents documents to index
     * @param options chunking and embedding batch options
     * @return number of indexed documents, or indexed chunks when
     *     chunking is enabled
     */
    public int indexDocuments(
        List<Document> documents,
        IndexDocumentsOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(documents, "documents");
        Objects.requireNonNull(options, "options");
        List<Document> request = List.copyOf(documents);
        List<Map<String, Object>> values = new ArrayList<>(request.size());
        for (Document document : request) {
            values.add(documentMap(document));
        }

        long count = RuntimeValueMapper.requireNonNegativeLong(
            invokeCancellable(
                "index_documents",
                new Object[] { values, indexDocumentsOptionsMap(options) },
                1,
                0
            ),
            "indexed document count"
        );
        if (count > Integer.MAX_VALUE) {
            throw new AitherException(
                AitherErrorCode.INTERNAL_ERROR, "Indexed document count exceeds Java list limits");
        }
        return (int)count;
    }

    private static Map<String, Object> indexDocumentsOptionsMap(
        IndexDocumentsOptions options
    ) {
        Map<String, Object> value = new LinkedHashMap<>();
        if (options.chunking() != null) {
            Map<String, Object> chunking = new LinkedHashMap<>();
            chunking.put("max_chars", options.chunking().maxChars());
            chunking.put("overlap_chars", options.chunking().overlapChars());
            value.put("chunking", chunking);
        }
        if (options.embeddingBatchSize() != null) {
            value.put("embedding_batch_size", options.embeddingBatchSize());
        }
        return value;
    }

    /**
     * Deletes documents by ID using the configured VectorStore.
     *
     * <p>When an outbox queues the deletion, the returned count remains zero
     * until the remote store confirms the delete.</p>
     *
     * @param documentIds document IDs to delete; an empty list is allowed
     * @return number of deletions confirmed by the configured store
     */
    public int deleteDocuments(List<String> documentIds) {
        ensureStarted();
        Objects.requireNonNull(documentIds, "documentIds");
        List<String> request = List.copyOf(documentIds);
        long count = RuntimeValueMapper.requireNonNegativeLong(
            invokeCancellable(
                "delete_documents",
                new Object[] { request, Map.of() },
                1,
                0
            ),
            "deleted document count"
        );
        if (count > request.size()) {
            throw new AitherException(AitherErrorCode.INTERNAL_ERROR, 
                "Deleted document count exceeds the number of requested IDs"
            );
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
        return retrieve(query, RetrieveOptions.of(limit));
    }

    /**
     * Embeds a query and retrieves VectorStore results in adapter ranking
     * order, optionally restricted by a metadata equality filter and an
     * inclusive {@code minScore} threshold in the store's own score
     * scale. A store without declared support for either fails
     * explicitly.
     *
     * @param query non-empty query text
     * @param options result limit, optional metadata filter, and
     *     optional minimum score
     * @return immutable search results in relevance order
     */
    public List<VectorSearchResult> retrieve(
        String query,
        RetrieveOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(query, "query");
        Objects.requireNonNull(options, "options");
        if (query.isBlank()) {
            throw new IllegalArgumentException("query must not be blank");
        }
        Map<String, Object> value = new LinkedHashMap<>();
        value.put("limit", options.limit());
        if (options.filter() != null) {
            value.put("filter", options.filter());
        }
        if (options.minScore() != null) {
            value.put("min_score", options.minScore());
        }
        return RuntimeValueMapper.readVectorSearchResults(
            invokeCancellable(
                "retrieve",
                new Object[] { query, value },
                1,
                0
            )
        );
    }

    /**
     * Reports how stored entries line up with the current embedding
     * model. Search filters by model and dimensions, so stale entries
     * are orphaned until {@link #reindexEmbeddings} migrates them.
     *
     * @return embedding index status for the configured store
     */
    public EmbeddingIndexStatus embeddingIndexStatus() {
        return embeddingIndexStatus(EmbeddingMigrationOptions.defaults());
    }

    /**
     * Reports how stored entries line up with the current embedding
     * model, optionally inspecting an old store given as the source.
     *
     * @param options migration options
     * @return embedding index status
     */
    public EmbeddingIndexStatus embeddingIndexStatus(
        EmbeddingMigrationOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(options, "options");
        return RuntimeValueMapper.readEmbeddingIndexStatus(
            invokeCancellable(
                "embedding_index_status",
                new Object[] { embeddingMigrationOptionsMap(options, false) },
                0,
                0
            )
        );
    }

    /**
     * Reindexes stale entries in place from their stored text and
     * metadata using the current embedding model.
     *
     * @return reindex outcome
     */
    public ReindexEmbeddingsResult reindexEmbeddings() {
        return reindexEmbeddings(EmbeddingMigrationOptions.defaults());
    }

    /**
     * Reindexes entries from their stored text and metadata using the
     * current embedding model. With a source store, every source entry
     * is migrated into the configured store, which is how a dimension
     * change moves to a new table or collection.
     *
     * @param options migration options
     * @return reindex outcome
     */
    public ReindexEmbeddingsResult reindexEmbeddings(
        EmbeddingMigrationOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(options, "options");
        return RuntimeValueMapper.readReindexEmbeddingsResult(
            invokeCancellable(
                "reindex_embeddings",
                new Object[] { embeddingMigrationOptionsMap(options, true) },
                0,
                0
            )
        );
    }

    /**
     * Prunes tombstones older than the configured retention window
     * (30 days by default) and backfills a deletion time onto
     * tombstones recorded before timestamps existed. Built-in stores
     * also prune opportunistically on writes.
     *
     * @return prune outcome
     */
    public PruneTombstonesResult pruneTombstones() {
        return pruneTombstones(PruneTombstonesOptions.defaults());
    }

    /**
     * Prunes tombstones with an optional retention override.
     *
     * @param options prune options
     * @return prune outcome
     */
    public PruneTombstonesResult pruneTombstones(
        PruneTombstonesOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(options, "options");
        Map<String, Object> value = new LinkedHashMap<>();
        if (options.retentionSeconds() != null) {
            value.put("retention_seconds", options.retentionSeconds());
        }
        if (options.nowEpochSeconds() != null) {
            value.put("now_epoch_seconds", options.nowEpochSeconds());
        }
        return RuntimeValueMapper.readPruneTombstonesResult(
            invokeCancellable(
                "prune_tombstones",
                new Object[] { value },
                0,
                0
            )
        );
    }

    private static Map<String, Object> embeddingMigrationOptionsMap(
        EmbeddingMigrationOptions options,
        boolean allowDeleteStale
    ) {
        if (options.deleteStale() && !allowDeleteStale) {
            throw new IllegalArgumentException(
                "deleteStale is only valid for reindexEmbeddings"
            );
        }
        Map<String, Object> value = new LinkedHashMap<>();
        if (options.source() != null) {
            Map<String, Object> source = new LinkedHashMap<>(
                options.source().options()
            );
            source.put("provider", options.source().provider());
            value.put("source", source);
        }
        if (options.batchSize() != null) {
            value.put("batch_size", options.batchSize());
        }
        if (options.model() != null) {
            value.put("model", options.model());
            value.put("dimensions", options.dimensions());
        }
        if (allowDeleteStale && options.deleteStale()) {
            value.put("delete_stale", true);
        }
        return value;
    }

    /**
     * Deletes a persisted Aitheron session after its resident Aitheron is closed.
     *
     * @param sessionId stable host-selected session ID
     */
    public void deleteAitheronSession(String sessionId) {
        ensureStarted();
        Objects.requireNonNull(sessionId, "sessionId");
        if (sessionId.isBlank()) {
            throw new IllegalArgumentException("sessionId must not be blank");
        }
        invokeInternal(
            "delete_aitheron_session",
            new Object[] { sessionId },
            false
        );
    }

    /**
     * Attempts to deliver pending writes for configured persistent stores,
     * honoring each operation's scheduled retry time.
     *
     * @return immutable retry results keyed by capability name
     */
    public Map<String, PersistenceRetryResult> retryPersistence() {
        return retryPersistence(false);
    }

    /**
     * Attempts to deliver pending writes for configured persistent stores.
     *
     * @param force attempt delivery even before an operation's scheduled
     *     retry time
     * @return immutable retry results keyed by capability name
     */
    public Map<String, PersistenceRetryResult> retryPersistence(boolean force) {
        ensureStarted();
        return RuntimeValueMapper.readPersistenceRetryResults(
            invokeInternal(
                "retry_persistence",
                new Object[] { Map.of("force", force) },
                true
            )
        );
    }

    /**
     * Returns pending and failed write status for configured persistent stores.
     *
     * @return immutable statuses keyed by capability name
     */
    public Map<String, PersistenceStatus> persistenceStatus() {
        ensureStarted();
        return RuntimeValueMapper.readPersistenceStatuses(
            invokeInternal("persistence_status", new Object[0], true)
        );
    }

    /**
     * Submits an asynchronous host tool operation to the Runtime scheduler.
     *
     * @param request tool request with {@code name}, optional {@code arguments},
     *     and optional {@code timeout_ms}
     * @return the async execution identifier assigned by the Runtime
     */
    public long submitAsyncTool(Map<String, Object> request) {
        Objects.requireNonNull(request, "request");
        ensureStarted();
        Object result = invokeInternal(
            "submit_async_tool",
            new Object[] { request },
            true
        );
        return RuntimeValueMapper.requirePositiveLong(result, "async tool execution identifier");
    }

    /**
     * Submits an asynchronous storage operation to the Runtime scheduler.
     *
     * @param request storage request with {@code capability}, {@code operation},
     *     optional {@code arguments}, and optional {@code timeout_ms}
     * @return the async execution identifier assigned by the Runtime
     */
    public long submitAsyncStorage(Map<String, Object> request) {
        Objects.requireNonNull(request, "request");
        ensureStarted();
        Object result = invokeInternal(
            "submit_async_storage",
            new Object[] { request },
            true
        );
        return RuntimeValueMapper.requirePositiveLong(result, "async storage execution identifier");
    }

    /**
     * Cancels a pending asynchronous tool or storage operation.
     *
     * @param id async execution identifier returned by {@link #submitAsyncTool}
     *     or {@link #submitAsyncStorage}
     * @return {@code true} if the operation was cancelled, {@code false} if it
     *     was not found or already completed
     */
    public boolean cancelAsyncTool(long id) {
        ensureStarted();
        Object result = invokeInternal(
            "cancel_async_tool",
            new Object[] { id },
            true
        );
        return RuntimeValueMapper.requireBoolean(result, "async tool cancellation result");
    }

    /**
     * Delivers a terminal result for a completed asynchronous tool or storage
     * operation.
     *
     * @param id async execution identifier
     * @param result successful result value, or null on failure
     * @param failure failure information, or null on success
     * @return {@code true} if the result was accepted, {@code false} if the
     *     operation was not found, already finished or expired, or is still
     *     queued
     */
    public boolean completeAsyncTool(long id, Object result, Object failure) {
        ensureStarted();
        Object r = invokeInternal(
            "complete_async_tool",
            new Object[] { id, result, failure },
            true
        );
        return RuntimeValueMapper.requireBoolean(r, "async tool completion result");
    }

    /**
     * Drains completion and cancellation events for asynchronous tools and
     * storage operations.
     *
     * @return immutable list of async tool results; may be empty
     */
    public java.util.List<AsyncToolResult> pollAsyncTools() {
        ensureStarted();
        Object raw = invokeInternal("poll_async_tools", new Object[0], true);
        return RuntimeValueMapper.readAsyncToolResults(raw);
    }

    /**
     * Registers an observability event listener. The SDK drains the
     * Runtime's bounded event buffer after each synchronous operation
     * and delivers events in emission order on the calling thread; a
     * throwing listener never fails the operation that produced the
     * event. Registering a listener consumes the buffer, so
     * {@link #pollObservabilityEvents()} then only sees events no
     * listener took.
     *
     * @param listener event listener
     * @return a runnable that unregisters the listener
     */
    public Runnable onEvent(Consumer<ObservabilityEvent> listener) {
        Objects.requireNonNull(listener, "listener");
        if (eventListeners.size() >= 64) {
            throw new AitherException(AitherErrorCode.INTERNAL_ERROR, 
                "observability listener limit exceeded: at most 64");
        }
        eventListeners.add(listener);
        return () -> eventListeners.remove(listener);
    }

    /**
     * Drains pending observability events: provider, tool, retrieval,
     * embedding, agent step and run spans with trace correlation, usage,
     * and cost when a host price table priced the call.
     *
     * @return drained events and the bounded-buffer drop count
     */
    public ObservabilityEventBatch pollObservabilityEvents() {
        ensureStarted();
        Object raw = invokeInternal(
            "poll_observability_events", new Object[0], true);
        return RuntimeValueMapper.readObservabilityEvents(raw);
    }

    /**
     * Aggregated token usage and cost for this Runtime: totals, a bounded
     * provider/model breakdown, and a bounded per-Aitheron breakdown.
     * Cost is absent, not zero, when no host price table priced a call.
     *
     * @return usage snapshot with totals and breakdowns
     */
    @SuppressWarnings("unchecked")
    public Map<String, Object> usageSnapshot() {
        ensureStarted();
        Object raw = invokeInternal("usage_snapshot", new Object[0], true);
        if (raw instanceof Map<?, ?> map) {
            return (Map<String, Object>) map;
        }
        throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
            "Runtime returned an invalid usage snapshot");
    }

    /**
     * Drains scheduler events so the Runtime can be stopped cleanly after
     * asynchronous operations complete.
     */
    void drainAsyncEvents() {
        ensureStarted();
        invokeInternal("drain_async_events", new Object[0], false);
    }

    /**
     * Invokes a Runtime method by name for advanced integrations.
     * Lifecycle and extension dispatch are managed by the SDK, so
     * declared extension functions cannot bypass the typed interface
     * through this escape hatch.
     */
    public Object invoke(String method, Object... arguments) {
        Objects.requireNonNull(method, "method");
        Objects.requireNonNull(arguments, "arguments");
        if (method.equals("start") || method.equals("stop")) {
            throw new IllegalArgumentException("Runtime lifecycle is managed by the SDK");
        }
        if (EXTENSION_DISPATCH_METHODS.contains(method)) {
            throw new IllegalArgumentException(
                "Extension loading and invocation are managed by the SDK; "
                    + "use loadExtension, loadExtensions, extensionInterface, "
                    + "or invokeUndeclaredExtensionOperation");
        }
        rejectInternalOptionsForInvoke(method, arguments);
        ensureStarted();
        return invokeInternal(method, arguments, true);
    }

    /**
     * Discovers and starts extensions using typed source options.
     *
     * <p>May be called before {@link #start()} so extensions can register
     * startup hooks such as observability event callbacks, or after start
     * for extensions that do not need them.
     *
     * @param options extension discovery and loading options
     * @return metadata for successful and failed extensions
     */
    public List<?> loadExtensions(ExtensionLoadOptions options) {
        Objects.requireNonNull(options, "options");
        ensureCanLoadExtensions();
        Object result = invokeInternal(
            "load_extensions", new Object[] { options.toLuaOptions() }, true);
        if (result instanceof List<?> extensions) {
            extensions.forEach(this::rememberExtensionDeclaration);
            return List.copyOf(extensions);
        }
        throw new AitherException(
            AitherErrorCode.EXTENSION_ERROR, "Extension loader did not return a list");
    }

    /**
     * Loads one extension from its manifest path. May be called before
     * {@link #start()} so the extension can register startup hooks.
     *
     * @param manifestPath path to the extension manifest.lua
     * @param configuration extension configuration values
     * @return load metadata, including the typed function declaration
     *     when the extension declares one
     */
    public Map<String, Object> loadExtension(
        String manifestPath,
        @Nullable Map<String, ?> configuration
    ) {
        Objects.requireNonNull(manifestPath, "manifestPath");
        ensureCanLoadExtensions();
        Object result = invokeInternal(
            "load_extension",
            new Object[] {
                manifestPath,
                configuration == null ? Map.of() : configuration
            },
            true);
        if (result instanceof Map<?, ?> metadata) {
            rememberExtensionDeclaration(metadata);
            @SuppressWarnings("unchecked")
            Map<String, Object> typed = (Map<String, Object>) metadata;
            return typed;
        }
        throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
            "Extension loader did not return metadata");
    }

    /**
     * Reads the normalized declaration document of an extension
     * without loading or executing it: the entrypoint is never
     * evaluated and nothing is registered in this Runtime. Build
     * tools and code generators consume the document; the Maven
     * plugin uses it to generate the typed interface during the
     * build, so no manual generation program is needed.
     *
     * <p>May be called before {@link #start()} or after it.
     *
     * @param manifestPath path to the extension manifest.lua
     * @return the declaration document
     */
    public ExtensionDeclarationDocument readExtensionDeclaration(
        String manifestPath
    ) {
        Objects.requireNonNull(manifestPath, "manifestPath");
        ensureCanLoadExtensions();
        Object result = invokeInternal(
            "read_extension_declaration",
            new Object[] { manifestPath },
            true);
        return ExtensionDeclarationDocument.fromDocument(result);
    }

    /** Loads one extension with no configuration. */
    public Map<String, Object> loadExtension(String manifestPath) {
        return loadExtension(manifestPath, Map.of());
    }

    /**
     * Returns the typed function declaration captured when the extension
     * was loaded, or null when it declares none or was not loaded
     * through this Runtime.
     */
    public @Nullable ExtensionDeclaration extensionDeclaration(String extensionName) {
        ExtensionInterfaces.Identity identity = extensionIdentities.get(
            Objects.requireNonNull(extensionName, "extensionName"));
        return identity == null ? null : identity.declaration();
    }

    /**
     * Creates a typed handle for a loaded extension from its declared
     * functions.
     *
     * <p>Static extensions are known at build time: the build
     * generates the interface from the declaration document before
     * the application compiles, and
     * {@link #loadExtension(Class)} returns this handle ready
     * at load. This method covers the same handle for an extension
     * loaded through discovery, and the dynamic path: a
     * developer-written interface for an extension only discovered at
     * runtime, whose methods must name declared functions. A
     * generated interface is validated against the loaded extension
     * name, version, compatibility level and declaration fingerprint;
     * divergence fails here naming the field, not at call time.
     *
     * @param extensionName declared extension name
     * @param interfaceType generated or developer-written interface
     * @param <T> interface type
     * @return handle implementing the interface
     */
    public <T> T extensionInterface(
        String extensionName,
        Class<T> interfaceType
    ) {
        Objects.requireNonNull(interfaceType, "interfaceType");
        ExtensionInterfaces.Identity identity =
            extensionIdentities.get(
                Objects.requireNonNull(extensionName, "extensionName"));
        if (identity == null) {
            throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                "Extension " + extensionName
                    + " has no typed function declaration captured at load");
        }
        ExtensionInterfaces.validate(interfaceType, identity);
        return ExtensionInterfaces.create(
            this, extensionName, interfaceType, identity.declaration());
    }

    /**
     * Loads one static extension and returns its typed handle ready.
     *
     * <p>One declaration is the whole flow: the interface generated
     * from {@code @AitherExtensions("metrics")} embeds the
     * conventional manifest path resolved at build time, and this
     * load uses it, so the load site repeats no path. The extension
     * is validated against the identity embedded in the generated
     * interface before it is loaded; loading a different version or
     * declaration than the application was built against fails
     * explicitly without initialize or start running. May be called
     * before {@link #start()} so the extension can register startup
     * hooks; invoking its functions
     * still requires a started Runtime.
     *
     * @param interfaceType interface generated at build time
     * @param <T> generated interface type
     * @return typed handle for the loaded extension
     */
    public <T> T loadExtension(Class<T> interfaceType) {
        return loadExtension(Map.of(), interfaceType);
    }

    /**
     * Loads one static extension with configuration by the
     * conventional manifest path embedded in its generated
     * interface. See {@link #loadExtension(Class)}.
     *
     * @param configuration extension configuration values
     * @param interfaceType interface generated at build time
     * @param <T> generated interface type
     * @return typed handle for the loaded extension
     */
    public <T> T loadExtension(
        Map<String, ?> configuration,
        Class<T> interfaceType
    ) {
        Objects.requireNonNull(interfaceType, "interfaceType");
        String manifestPath = ExtensionInterfaces.manifestPath(interfaceType);
        if (manifestPath == null) {
            throw new IllegalArgumentException(
                "Interface " + interfaceType.getName()
                    + " carries no embedded manifest path; it was not"
                    + " generated from a static extension declaration,"
                    + " so load it with the explicit"
                    + " loadExtension(String, Class) form");
        }
        return loadExtension(manifestPath, configuration, interfaceType);
    }

    /**
     * Loads one static extension from an explicit manifest path and
     * returns its typed handle ready. Both forms are valid and
     * neither is deprecated: {@link #loadExtension(Class)} loads by
     * the conventional path embedded in the generated interface, and
     * this form loads from the stated path, for an extension
     * installed outside the conventional location or when the call
     * site prefers stating it.
     *
     * @param manifestPath path to the extension manifest.lua
     * @param interfaceType interface generated at build time
     * @param <T> generated interface type
     * @return typed handle for the loaded extension
     */
    public <T> T loadExtension(
        String manifestPath,
        Class<T> interfaceType
    ) {
        return loadExtension(manifestPath, Map.of(), interfaceType);
    }

    /**
     * Loads one static extension from an explicit manifest path with
     * configuration and returns its typed handle ready. See
     * {@link #loadExtension(String, Class)}.
     *
     * @param manifestPath path to the extension manifest.lua
     * @param configuration extension configuration values
     * @param interfaceType interface generated at build time
     * @param <T> generated interface type
     * @return typed handle for the loaded extension
     */
    public <T> T loadExtension(
        String manifestPath,
        Map<String, ?> configuration,
        Class<T> interfaceType
    ) {
        Objects.requireNonNull(interfaceType, "interfaceType");
        // Validate the generated identity against the declaration
        // document before loading, so a stale interface fails
        // without the extension's initialize or start ever running
        // and without leaving a loaded extension behind that the
        // caller was told failed to load. Reading the document
        // evaluates only the manifest and declaration, exactly as
        // the loader does, and registers nothing. The loaded
        // extension is validated again below, so a package swapped
        // between the two reads still fails explicitly.
        ExtensionDeclarationDocument document =
            readExtensionDeclaration(manifestPath);
        if (document.declaration() == null) {
            throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                "Extension " + document.name()
                    + " declares no typed functions; there is no typed"
                    + " interface to load it through");
        }
        ExtensionInterfaces.validate(
            interfaceType,
            new ExtensionInterfaces.Identity(
                document.name(),
                document.version(),
                document.compatibility(),
                document.declaration()));
        Map<String, Object> metadata =
            loadExtension(manifestPath, configuration);
        Object name = metadata.get("name");
        if (!(name instanceof String extensionName)) {
            throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                "Extension loader did not return a name for "
                    + manifestPath);
        }
        return extensionInterface(extensionName, interfaceType);
    }

    private void rememberExtensionDeclaration(Object metadata) {
        if (metadata instanceof Map<?, ?> map
            && map.get("name") instanceof String name) {
            ExtensionDeclaration declaration =
                ExtensionDeclaration.fromLoadMetadata(map);
            if (declaration != null) {
                extensionIdentities.put(
                    name,
                    new ExtensionInterfaces.Identity(
                        name,
                        map.get("version") instanceof String version
                            ? version
                            : null,
                        map.get("compatibility") instanceof Number level
                            ? level.intValue()
                            : 0,
                        declaration));
            }
        }
    }

    /** Returns the capabilities declared by loaded extensions. */
    public Object extensionCapabilities() {
        ensureStarted();
        return invokeInternal("extension_capabilities", new Object[0], true);
    }

    /**
     * Typed dispatch for the handle created by
     * {@link #extensionInterface(String, Class)}. The Runtime rejects
     * operations that are not declared functions.
     */
    Object invokeDeclaredExtension(
        String extensionName,
        String operation,
        ExtensionArguments arguments
    ) {
        Objects.requireNonNull(arguments, "arguments");
        ensureStarted();
        return invokeInternal(
            "invoke_declared_extension",
            new Object[] {
                Objects.requireNonNull(extensionName, "extensionName"),
                Objects.requireNonNull(operation, "operation"),
                arguments.toLuaTable()
            },
            true
        );
    }

    /**
     * Escape hatch for extension operations that are not declared
     * functions, such as operations of an extension that ships no
     * declaration. Declared functions are rejected here and in the
     * Runtime; call them through
     * {@link #extensionInterface(String, Class)} so results are the
     * generated records instead of {@code Object}.
     */
    public Object invokeUndeclaredExtensionOperation(
        String extensionName,
        String operation,
        ExtensionArguments arguments
    ) {
        Objects.requireNonNull(arguments, "arguments");
        Objects.requireNonNull(extensionName, "extensionName");
        Objects.requireNonNull(operation, "operation");
        rejectDeclaredFunction(extensionName, operation);
        ensureStarted();
        return invokeInternal(
            "invoke_undeclared_extension",
            new Object[] {
                extensionName,
                operation,
                arguments.toLuaTable()
            },
            true
        );
    }

    /** Invokes an undeclared operation that takes no arguments. */
    public Object invokeUndeclaredExtensionOperation(
        String extensionName,
        String operation
    ) {
        return invokeUndeclaredExtensionOperation(
            extensionName, operation, ExtensionArguments.empty());
    }

    /**
     * Escape hatch for capability operations that are not declared
     * functions. Declared functions are rejected; call them through
     * {@link #extensionInterface(String, Class)}.
     */
    public Object invokeUndeclaredExtensionCapabilityOperation(
        String capability,
        String extensionName,
        String operation,
        ExtensionArguments arguments
    ) {
        Objects.requireNonNull(arguments, "arguments");
        Objects.requireNonNull(capability, "capability");
        Objects.requireNonNull(extensionName, "extensionName");
        Objects.requireNonNull(operation, "operation");
        rejectDeclaredFunction(extensionName, operation);
        ensureStarted();
        return invokeInternal(
            "invoke_undeclared_extension_capability",
            new Object[] {
                capability,
                extensionName,
                operation,
                arguments.toLuaTable()
            },
            true
        );
    }

    private void rejectDeclaredFunction(String extensionName, String operation) {
        ExtensionInterfaces.Identity identity =
            extensionIdentities.get(extensionName);
        ExtensionDeclaration declaration =
            identity == null ? null : identity.declaration();
        if (declaration != null
            && declaration.functions().containsKey(operation)) {
            throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                "Extension operation " + extensionName + "." + operation
                    + " is a declared function; call it through"
                    + " extensionInterface instead of the undeclared"
                    + " operation escape hatch");
        }
    }

    /**
     * Stops the Runtime with a bounded drain/cancel contract.
     *
     * @param mode drain in-flight work or cancel it immediately
     * @param timeout stop deadline, or null for no deadline; when it
     *     expires the Runtime stops anyway, cancelling any remaining
     *     in-flight work
     */
    public void stop(RuntimeStopMode mode, @Nullable Duration timeout) {
        Objects.requireNonNull(mode, "mode");
        final String modeName = mode.wireName();
        final Double timeoutSec;
        if (timeout != null) {
            if (timeout.isZero() || timeout.isNegative()) {
                throw new IllegalArgumentException(
                    "stop timeout must be positive");
            }
            timeoutSec = timeout.toMillis() / 1000.0;
        } else {
            timeoutSec = null;
        }

        cancelAllStreamTokens();
        AtomicReference<List<ObservabilityEvent>> finalEvents =
            new AtomicReference<>(List.of());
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
                closeOperation = submitOwnerWork(() -> {
                    try {
                        asyncAgentChats.cancelAllOnOwner(currentHandle);
                        if (stopRuntime) {
                            Map<String, Object> shimOptions = new java.util.HashMap<>();
                            shimOptions.put("mode", modeName);
                            if (timeoutSec != null) {
                                shimOptions.put("timeout", timeoutSec);
                            }
                            nativeInvoke(
                                currentHandle,
                                "stop",
                                new Object[] { shimOptions },
                                false
                            );
                            if (!eventListeners.isEmpty()) {
                                try {
                                    Object raw = nativeInvoke(
                                        currentHandle,
                                        "poll_observability_events",
                                        new Object[0],
                                        true
                                    );
                                    finalEvents.set(RuntimeValueMapper
                                        .readObservabilityEvents(raw)
                                        .events());
                                } catch (RuntimeException | Error ignored) {
                                    // Final drain is best effort.
                                }
                            }
                        }
                    } finally {
                        nativeDestroy(currentHandle);
                    }
                });
                operation = closeOperation;
            }
        }
        try {
            awaitOperation(operation, "Could not stop the Aither Runtime");
        } finally {
            deliverObservabilityEvents(finalEvents.get());
            ownerExecutor.shutdown();
            releaseAllStreamCancellationTokens();
        }
    }

    /** Stops the Runtime with no stop deadline. */
    public void stop(RuntimeStopMode mode) {
        stop(mode, null);
    }

    /** Stops the Runtime draining in-flight work, with no deadline. */
    public void stop() {
        stop(RuntimeStopMode.DRAIN, null);
    }

    @Override
    public void close() {
        stop(RuntimeStopMode.CANCEL, null);
    }

    ChatResponse chatAitheron(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        return chatAitheron(id, message, options, 0);
    }

    private ChatResponse chatAitheron(
        long id,
        ChatMessage message,
        Map<String, ?> options,
        long cancelToken
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        if (!hostTools.isEmpty()) {
            try (ChatStream stream =
                    openAitheronChatStream(id, message, options, cancelToken)) {
                while (stream.hasNext()) {
                    ChatStreamEvent event = stream.next();
                    if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                        return event.response();
                    }
                }
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aitheron chat stream ended without a completion event"
                );
            }
        }
        return RuntimeValueMapper.readChatResponse(
            invokeCancellable(
                "aitheron_chat",
                new Object[] { id, chatMessageMap(message), options },
                2,
                id
            )
        );
    }

    CompletableFuture<ChatResponse> chatAitheronAsync(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        if (!hostTools.isEmpty()) {
            // Host-tool chat runs over a stream on the owner thread, so
            // future cancellation must reach that stream's native token;
            // cancelling the supplyAsync future alone would leave the
            // provider call running to completion.
            final long cancelToken;
            try {
                cancelToken = createStreamCancellationToken(id);
            } catch (RuntimeException | Error error) {
                return CompletableFuture.failedFuture(error);
            }
            CompletableFuture<ChatResponse> future;
            try {
                future = CompletableFuture.supplyAsync(
                    () -> {
                        try {
                            return chatAitheron(id, message, options, cancelToken);
                        } catch (RuntimeException | Error error) {
                            // The stream owns the token once it exists and
                            // releases it on close; this only reclaims a
                            // token whose stream never opened.
                            releaseStreamCancellationToken(cancelToken);
                            throw error;
                        }
                    },
                    // Counted as queued owner work so the async wait
                    // loop yields the owner thread to it between slices.
                    this::executeOwnerWork
                );
            } catch (RuntimeException | Error error) {
                streamCancellation.finish(cancelToken);
                throw error;
            }
            future.whenComplete((response, failure) -> {
                if (future.isCancelled()) {
                    streamCancellation.cancel(cancelToken);
                }
            });
            return future;
        }
        return asyncAgentChats.submit(id, chatMessageMap(message), options);
    }

    ChatStream openAitheronChatStream(
        long id,
        ChatMessage message,
        Map<String, ?> options
    ) {
        return openAitheronChatStream(id, message, options, 0);
    }

    private ChatStream openAitheronChatStream(
        long id,
        ChatMessage message,
        Map<String, ?> options,
        long existingCancelToken
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        ProviderConfiguration.rejectInternalOptions(options);
        long cancelToken = existingCancelToken != 0
            ? existingCancelToken
            : createStreamCancellationToken(id);
        try {
            registerStreamCancellationToken(cancelToken);
            Object result = invokeInternal(
                "open_aitheron_chat_stream",
                new Object[] {
                    id,
                    chatMessageMap(message),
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
            releaseStreamCancellationTokenAfterFailure(cancelToken, error);
            throw error;
        }
    }

    AgentStream openAitheronAgentStream(
        long id,
        ChatMessage message,
        AgentRunOptions options
    ) {
        ensureStarted();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        long cancelToken = createStreamCancellationToken(id);
        try {
            registerStreamCancellationToken(cancelToken);
            Object result = invokeInternal(
                "open_aitheron_agent_stream",
                new Object[] {
                    id,
                    chatMessageMap(message),
                    withCancellationToken(options.toRuntimeOptions(), cancelToken)
                },
                true
            );
            long streamId = RuntimeValueMapper.requirePositiveLong(
                result,
                "Aitheron agent stream identifier"
            );
            return new AgentStream(this, streamId, cancelToken, options);
        } catch (RuntimeException | Error error) {
            releaseStreamCancellationTokenAfterFailure(cancelToken, error);
            throw error;
        }
    }

    Object nextChatStream(long id) {
        ensureStarted();
        return invokeInternal("next_chat_stream", new Object[] { id }, true);
    }

    boolean dispatchHostToolStreamEvent(long streamId, Object value) {
        if (!(value instanceof Map<?, ?> event)
            || !"tool_call_requested".equals(event.get("type"))) {
            return false;
        }
        Map<String, Object> envelope = executeHostTool(event);
        invokeInternal(
            "submit_tool_result",
            new Object[] { streamId, event.get("id"), Map.copyOf(envelope) },
            false
        );
        return true;
    }

    boolean dispatchAgentStreamEvent(
        long streamId,
        Object value,
        AgentRunOptions options
    ) {
        if (!(value instanceof Map<?, ?> event)) {
            return false;
        }
        if ("tool_calls_requested".equals(event.get("type"))) {
            if (!(event.get("calls") instanceof List<?> calls)) {
                throw new AitherException(AitherErrorCode.INVALID_TOOL_RESULT, 
                    "Host tool batch request has invalid calls");
            }
            dispatchHostToolBatch(streamId, calls);
            return true;
        }
        if ("approval_requested".equals(event.get("type"))) {
            AgentEvent approvalEvent =
                RuntimeValueMapper.readAgentStreamEvent(value);
            options.notifyEvent(approvalEvent);
            for (AgentApprovalRequest request : approvalEvent.approvals()) {
                Map<String, Object> decision =
                    decideApproval(options.approvalHandler(), request);
                invokeInternal(
                    "submit_tool_approval",
                    new Object[] { streamId, request.id(), decision },
                    false
                );
            }
            return true;
        }
        return false;
    }

    /**
     * Runs one host tool batch in parallel and submits each result as
     * it completes; the Runtime appends tool messages in call order.
     */
    private void dispatchHostToolBatch(long streamId, List<?> calls) {
        ExecutorService executor = Executors.newCachedThreadPool(
            daemonThreadFactory("aither-host-tool"));
        try {
            ExecutorCompletionService<Map.Entry<String, Map<String, Object>>>
                completion = new ExecutorCompletionService<>(executor);
            for (Object item : calls) {
                if (!(item instanceof Map<?, ?> call)) {
                    throw new AitherException(
                        AitherErrorCode.INVALID_TOOL_RESULT, 
                        "Host tool batch request has invalid calls");
                }
                completion.submit(() -> Map.entry(
                    String.valueOf(call.get("id")),
                    executeHostTool(call)));
            }
            for (int index = 0; index < calls.size(); index++) {
                Map.Entry<String, Map<String, Object>> completed;
                try {
                    completed = completion.take().get();
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new AitherException(AitherErrorCode.CANCELLED, 
                        "Interrupted while waiting for host tool results", error);
                } catch (ExecutionException error) {
                    Throwable cause = error.getCause();
                    if (cause instanceof RuntimeException runtimeError) {
                        throw runtimeError;
                    }
                    throw new AitherException(
                        AitherErrorCode.INVALID_TOOL_RESULT, 
                        "Host tool dispatch failed", cause);
                }
                invokeInternal(
                    "submit_tool_result",
                    new Object[] {
                        streamId, completed.getKey(), Map.copyOf(completed.getValue())
                    },
                    false
                );
            }
        } finally {
            executor.shutdownNow();
        }
    }

    /**
     * Asks the host approval handler for one tool call, bounded by the
     * approval timeout. An exception, a null decision, or a timeout
     * denies the tool; approval is never granted by default.
     */
    private Map<String, Object> decideApproval(
        AgentApprovalHandler handler,
        AgentApprovalRequest request
    ) {
        if (handler == null) {
            return Map.of(
                "approved", false,
                "code", "approval_handler_error",
                "reason", "No approval handler is registered for tool "
                    + request.name());
        }
        ExecutorService executor = Executors.newSingleThreadExecutor(
            daemonThreadFactory("aither-tool-approval"));
        try {
            Future<AgentApprovalDecision> pending =
                executor.submit(() -> handler.decide(request));
            AgentApprovalDecision decision;
            try {
                decision = pending.get(
                    request.timeoutMillis(), TimeUnit.MILLISECONDS);
            } catch (TimeoutException timeout) {
                pending.cancel(true);
                return Map.of(
                    "approved", false,
                    "code", "approval_timeout",
                    "reason", "Approval for tool " + request.name() + " timed out");
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                pending.cancel(true);
                return Map.of(
                    "approved", false,
                    "code", "approval_handler_error",
                    "reason", "Approval for tool " + request.name()
                        + " was interrupted");
            } catch (ExecutionException error) {
                Throwable cause = error.getCause();
                return Map.of(
                    "approved", false,
                    "code", "approval_handler_error",
                    "reason", "Approval handler failed for tool " + request.name()
                        + ": " + (cause == null ? "unknown" : cause.getMessage()));
            }
            if (decision == null) {
                return Map.of(
                    "approved", false,
                    "code", "approval_handler_error",
                    "reason", "Approval handler for tool " + request.name()
                        + " returned no decision");
            }
            Map<String, Object> result = new LinkedHashMap<>();
            result.put("approved", decision.approved());
            if (decision.reason() != null) {
                result.put("reason", decision.reason());
            }
            return Map.copyOf(result);
        } finally {
            executor.shutdownNow();
        }
    }

    private static ThreadFactory daemonThreadFactory(String name) {
        return runnable -> {
            Thread thread = new Thread(runnable, name);
            thread.setDaemon(true);
            return thread;
        };
    }

    private Map<String, Object> executeHostTool(Map<?, ?> event) {
        Object rawCallId = event.get("id");
        if (!(rawCallId instanceof String callId)
            || callId.isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_TOOL_RESULT, "Host tool request has an invalid call identifier");
        }
        Object rawToolName = event.get("name");
        if (!(rawToolName instanceof String toolName)
            || toolName.isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_TOOL_RESULT, "Host tool request has an invalid tool name");
        }
        Object rawArguments = event.get("arguments");
        if (!(rawArguments instanceof Map<?, ?> rawMap)) {
            throw new AitherException(
                AitherErrorCode.INVALID_TOOL_RESULT, "Host tool request has invalid arguments");
        }
        Map<String, Object> arguments = new LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : rawMap.entrySet()) {
            if (!(entry.getKey() instanceof String key)) {
                throw new AitherException(
                    AitherErrorCode.INVALID_TOOL_RESULT, "Host tool arguments must use string keys");
            }
            arguments.put(key, entry.getValue());
        }

        AitherTool tool = hostTools.get(toolName);
        Map<String, Object> envelope = new LinkedHashMap<>();
        if (tool == null) {
            envelope.put("ok", false);
            envelope.put("error", Map.of(
                "code", "tool_not_available",
                "message", "No Java host tool is registered for " + toolName
            ));
        } else {
            try {
                Object result = tool.execute(arguments);
                // A value that cannot cross the native boundary as
                // JSON-compatible data becomes a structured tool failure
                // the model can recover from, like a handler exception
                // or a timeout, instead of aborting the chat at the
                // serialization boundary.
                if (isSerializableToolResult(result)) {
                    envelope.put("ok", true);
                    if (result != null) {
                        envelope.put("result", result);
                    }
                } else {
                    envelope.put("ok", false);
                    envelope.put("error", Map.of(
                        "code", "invalid_tool_result",
                        "message", "Host tool " + toolName
                            + " returned a result that is not JSON-serializable"
                    ));
                }
            } catch (AitherTool.Failure failure) {
                envelope.put("ok", false);
                envelope.put("error", Map.of(
                    "code", failure.code(),
                    "message", failure.getMessage() == null
                        ? "Aither host tool failed"
                        : failure.getMessage()
                ));
            } catch (Throwable failure) {
                envelope.put("ok", false);
                envelope.put("error", Map.of(
                    "code", "tool_failed",
                    "message", failure.getMessage() == null
                        ? "Aither host tool failed"
                        : failure.getMessage()
                ));
            }
        }
        return envelope;
    }

    /**
     * Mirrors what the native boundary accepts: null, booleans, finite
     * numbers, strings without NUL, lists, and maps with string keys,
     * nested at most 60 levels without cycles (the native
     * boundary allows 64 including the result envelope).
     */
    private static boolean isSerializableToolResult(Object value) {
        return isSerializableToolResult(
            value,
            Collections.newSetFromMap(new IdentityHashMap<>()),
            0
        );
    }

    private static boolean isSerializableToolResult(
        Object value,
        Set<Object> ancestors,
        int depth
    ) {
        if (value == null || value instanceof Boolean) {
            return true;
        }
        if (value instanceof Number number) {
            return Double.isFinite(number.doubleValue());
        }
        if (value instanceof String text) {
            return text.indexOf('\0') < 0;
        }
        if (depth > 60 || !ancestors.add(value)) {
            return false;
        }
        try {
            if (value instanceof List<?> list) {
                for (Object item : list) {
                    if (!isSerializableToolResult(item, ancestors, depth + 1)) {
                        return false;
                    }
                }
                return true;
            }
            if (value instanceof Map<?, ?> map) {
                for (Map.Entry<?, ?> entry : map.entrySet()) {
                    if (!(entry.getKey() instanceof String key)
                        || key.indexOf('\0') >= 0
                        || !isSerializableToolResult(
                            entry.getValue(), ancestors, depth + 1)) {
                        return false;
                    }
                }
                return true;
            }
            return false;
        } finally {
            ancestors.remove(value);
        }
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

    static AgentEvent readAgentStreamEvent(Object value) {
        return RuntimeValueMapper.readAgentStreamEvent(value);
    }

    private static Map<String, Object> chatMessageMap(ChatMessage message) {
        Object content = message.content();
        if (content instanceof List<?> list) {
            List<Object> converted = new ArrayList<>(list.size());
            for (Object entry : list) {
                converted.add(entry instanceof ContentPart part
                    ? part.toMap() : entry);
            }
            content = List.copyOf(converted);
        }
        return Map.of("role", message.role().wireName(), "content", content);
    }

    private static void rejectInternalOptionsForInvoke(String method, Object[] arguments) {
        int optionsIndex = switch (method) {
            case "retry_persistence", "embedding_index_status",
                "reindex_embeddings", "prune_tombstones" -> 0;
            case "retrieve", "retrieve_async", "chat", "open_chat_stream",
                "chat_stream", "run_agent", "open_agent_stream",
                "agent_stream" -> 1;
            case "aitheron_chat",
                "aitheron_chat_stream",
                "open_aitheron_chat_stream",
                "submit_aitheron_chat_stream",
                "aitheron_run_agent",
                "open_aitheron_agent_stream",
                "aitheron_agent_stream" -> 2;
            default -> -1;
        };
        if (optionsIndex >= 0
            && arguments.length > optionsIndex
            && arguments[optionsIndex] instanceof Map<?, ?> options) {
            ProviderConfiguration.rejectInternalOptions(options);
        }
    }

    private static Map<String, Object> documentMap(Document document) {
        Map<String, Object> value = new LinkedHashMap<>();
        value.put("id", document.id());
        value.put("text", document.text());
        if (document.metadata() != null) {
            value.put("metadata", document.metadata());
        }
        return value;
    }

    String rememberAitheron(long id, String text) {
        ensureStarted();
        Object result = invokeCancellable(
            "aitheron_remember",
            new Object[] { id, text, Map.of() },
            2,
            id
        );
        if (!(result instanceof String documentId) || documentId.isBlank()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Runtime returned an invalid memory document identifier");
        }
        return documentId;
    }

    void clearAitheronHistory(long id) {
        ensureStarted();
        invokeInternal("clear_aitheron_history", new Object[] { id }, false);
    }

    void destroyAitheron(long id) {
        if (handle == 0 || closeRequested) {
            return;
        }
        ensureStarted();
        invokeInternal("destroy_aitheron", new Object[] { id }, false);
    }

    /**
     * Returns a read-only snapshot of this Aitheron's context budget and usage.
     * The map keys are {@code context_budget}, {@code context_usage},
     * {@code context_usage_history}, {@code compaction}, {@code memory},
     * {@code compaction_stats}, {@code memory_stats}, {@code context_events},
     * {@code token_counter}, {@code token_counter_errors}, and
     * {@code token_counter_last_error}. Optional keys are absent when the
     * Runtime has no value for them.
     */
    Map<String, Object> contextAitheronUsage(long id) {
        ensureStarted();
        Object result = invokeInternal("aitheron_context_usage", new Object[] { id }, true);
        if (!(result instanceof Map<?, ?> map)) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Runtime returned an invalid Aitheron context usage");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> usage = (Map<String, Object>) map;
        return Map.copyOf(usage);
    }

    private long createStreamCancellationToken(long agentId) {
        return streamCancellation.create(agentId);
    }

    private void registerStreamCancellationToken(long tokenId) {
        long nativeToken = streamCancellation.nativeHandle(tokenId);
        runOnOwner(
            true,
            runtimeHandle -> nativeRegisterStreamCancelToken(
                runtimeHandle,
                tokenId,
                nativeToken
            )
        );
    }

    private static Map<String, Object> withCancellationToken(
        Map<String, ?> options,
        long token
    ) {
        Map<String, Object> streamOptions = new LinkedHashMap<>();
        streamOptions.putAll(options);
        streamOptions.put("_aither_cancel_token", token);
        return streamOptions;
    }

    void cancelStream(long token) {
        streamCancellation.cancel(token);
    }

    void finishStream(long token) {
        releaseStreamCancellationToken(token);
    }

    private void releaseStreamCancellationToken(long token) {
        if (!streamCancellation.contains(token)) {
            return;
        }
        boolean unregistered = runOnOwner(
            false,
            runtimeHandle -> nativeUnregisterStreamCancelToken(runtimeHandle, token)
        );
        if (!unregistered) {
            return;
        }
        streamCancellation.finish(token);
    }

    private void releaseStreamCancellationTokenAfterFailure(long token, Throwable failure) {
        try {
            releaseStreamCancellationToken(token);
        } catch (RuntimeException | Error releaseError) {
            failure.addSuppressed(releaseError);
        }
    }

    private void cancelAllStreamTokens() {
        streamCancellation.cancelAll(() -> closeRequested = true);
    }

    private void releaseAllStreamCancellationTokens() {
        streamCancellation.releaseAll();
    }

    void cancelAitheronStreams(long aitheronId) {
        streamCancellation.cancelAgent(aitheronId);
        asyncAgentChats.cancelAgent(aitheronId);
    }

    void releaseAitheronStreamTokens(long aitheronId) {
        List<Long> tokens = streamCancellation.tokensForAgent(aitheronId);
        for (long token : tokens) {
            boolean unregistered = runOnOwner(
                false,
                runtimeHandle -> nativeUnregisterStreamCancelToken(runtimeHandle, token)
            );
            if (!unregistered) {
                return;
            }
        }
        streamCancellation.releaseAgent(aitheronId);
    }

    private void executeOwnerWork(Runnable operation) {
        queuedOwnerWork.incrementAndGet();
        try {
            ownerExecutor.execute(() -> {
                queuedOwnerWork.decrementAndGet();
                operation.run();
            });
        } catch (RuntimeException | Error error) {
            queuedOwnerWork.decrementAndGet();
            throw error;
        }
    }

    private Future<?> submitOwnerWork(Runnable operation) {
        queuedOwnerWork.incrementAndGet();
        try {
            return ownerExecutor.submit(() -> {
                queuedOwnerWork.decrementAndGet();
                operation.run();
            });
        } catch (RuntimeException | Error error) {
            queuedOwnerWork.decrementAndGet();
            throw error;
        }
    }

    private <T> Future<T> submitOwnerWork(Callable<T> operation) {
        queuedOwnerWork.incrementAndGet();
        try {
            return ownerExecutor.submit(() -> {
                queuedOwnerWork.decrementAndGet();
                return operation.call();
            });
        } catch (RuntimeException | Error error) {
            queuedOwnerWork.decrementAndGet();
            throw error;
        }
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
                executeOwnerWork(() -> operation.accept(currentHandle));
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
                queuedOperation = submitOwnerWork(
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
            throw new AitherException(
                AitherErrorCode.INTERNAL_ERROR, "Runtime invocation must run on its owner thread");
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
            operation = submitOwnerWork(
                () -> nativeInvoke(currentHandle, method, arguments, captureResult)
            );
        }
        Object result = null;
        Throwable failure = null;
        try {
            result = awaitOperation(
                operation, "Could not invoke Runtime method " + method);
        } catch (RuntimeException | Error error) {
            failure = error;
        }
        if (!method.equals("poll_observability_events")
            && !method.equals("usage_snapshot")) {
            drainObservabilityEvents();
        }
        if (failure instanceof RuntimeException runtimeError) {
            throw ProviderConnectionErrors.enrich(
                runtimeError, providerEndpoints);
        }
        if (failure instanceof Error fatalError) {
            throw fatalError;
        }
        return result;
    }

    /**
     * Invoke one synchronous operation under a native cancellation
     * token, registered and unregistered in the same owner-thread
     * operation as the invocation. Runtime close (and Aitheron close,
     * through the agent association) cancels the token, which shuts
     * down the provider or VectorStore socket instead of waiting for
     * the answer, and the Runtime checks the token between embedding
     * batches and VectorStore stages. A synchronous call has no other
     * cancellation handle; cancelling chat work the caller still
     * controls goes through {@link Aitheron#chatAsync} or a stream.
     */
    private Object invokeCancellable(
        String method,
        Object[] arguments,
        int optionsIndex,
        long agentId
    ) {
        @SuppressWarnings("unchecked")
        Map<String, ?> options = (Map<String, ?>) arguments[optionsIndex];
        long cancelToken = createStreamCancellationToken(agentId);
        Object[] chatArguments = arguments.clone();
        chatArguments[optionsIndex] = withCancellationToken(options, cancelToken);
        AtomicBoolean started = new AtomicBoolean();
        AtomicBoolean unregistered = new AtomicBoolean();
        AtomicLong capturedHandle = new AtomicLong();
        Callable<Object> operation = () -> {
            started.set(true);
            long currentHandle = capturedHandle.get();
            long nativeToken = streamCancellation.nativeHandle(cancelToken);
            nativeRegisterStreamCancelToken(currentHandle, cancelToken, nativeToken);
            try {
                return nativeInvoke(currentHandle, method, chatArguments, true);
            } finally {
                nativeUnregisterStreamCancelToken(currentHandle, cancelToken);
                unregistered.set(true);
            }
        };
        Object result = null;
        Throwable failure = null;
        try {
            Future<Object> queued;
            synchronized (lifecycleLock) {
                ensureOpen();
                capturedHandle.set(handle);
                if (Thread.currentThread() == ownerThread.get()) {
                    queued = null;
                } else {
                    queued = submitOwnerWork(operation);
                }
            }
            if (queued == null) {
                try {
                    result = operation.call();
                } catch (RuntimeException | Error error) {
                    failure = error;
                } catch (Exception error) {
                    failure = new AitherException(
                        AitherErrorCode.INTERNAL_ERROR, 
                        "Could not invoke Runtime method " + method, error);
                }
            } else {
                try {
                    result = awaitOperation(
                        queued, "Could not invoke Runtime method " + method);
                } catch (RuntimeException | Error error) {
                    failure = error;
                }
            }
        } catch (RuntimeException | Error error) {
            failure = error;
        } finally {
            // A token whose operation never ran was never registered,
            // so it can be released here instead of retained to close.
            if (unregistered.get() || !started.get()) {
                streamCancellation.finish(cancelToken);
            }
        }
        drainObservabilityEvents();
        if (failure instanceof RuntimeException runtimeError) {
            throw ProviderConnectionErrors.enrich(
                runtimeError, providerEndpoints);
        }
        if (failure instanceof Error fatalError) {
            throw fatalError;
        }
        return result;
    }

    private void drainObservabilityEvents() {
        if (eventListeners.isEmpty()
            || Thread.currentThread() == ownerThread.get()
            || !drainingEvents.compareAndSet(false, true)) {
            return;
        }
        try {
            while (!eventListeners.isEmpty()) {
                ObservabilityEventBatch batch;
                try {
                    Object raw = invokeInternal(
                        "poll_observability_events", new Object[0], true);
                    batch = RuntimeValueMapper.readObservabilityEvents(raw);
                } catch (RuntimeException | Error error) {
                    return;
                }
                if (batch.events().isEmpty()) {
                    return;
                }
                deliverObservabilityEvents(batch.events());
            }
        } finally {
            drainingEvents.set(false);
        }
    }

    private void deliverObservabilityEvents(List<ObservabilityEvent> events) {
        for (ObservabilityEvent event : events) {
            for (Consumer<ObservabilityEvent> listener : eventListeners) {
                try {
                    listener.accept(event);
                } catch (RuntimeException | Error ignored) {
                    // Observability listeners never fail the operation.
                }
            }
        }
    }

    private void ensureOpen() {
        if (handle == 0 || closeRequested) {
            throw new AitherException(
                AitherErrorCode.RUNTIME_CLOSED, "Runtime has been closed");
        }
    }

    private void ensureCanLoadExtensions() {
        synchronized (lifecycleLock) {
            ensureOpen();
            if (starting) {
                throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                    "Extensions cannot be loaded while the Runtime is starting");
            }
        }
    }

    private void ensureStarted() {
        ensureOpen();
        if (!started) {
            throw new AitherException(
                AitherErrorCode.RUNTIME_NOT_STARTED, "Runtime has not been started");
        }
    }

    static <T> T executeOnOwner(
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
                throw new AitherException(
                    AitherErrorCode.INTERNAL_ERROR, "Could not run on the Lua owner thread", error);
            }
        }
        return awaitOperation(
            executor.submit(operation),
            "Could not run on the Lua owner thread"
        );
    }

    static <T> T awaitOperation(Future<T> operation, String message) {
        try {
            return operation.get();
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new AitherException(
                AitherErrorCode.INTERNAL_ERROR, message, error);
        } catch (ExecutionException error) {
            Throwable cause = error.getCause();
            if (cause instanceof RuntimeException runtimeError) {
                throw runtimeError;
            }
            if (cause instanceof Error fatalError) {
                throw fatalError;
            }
            throw new AitherException(
                AitherErrorCode.INTERNAL_ERROR, message, cause);
        }
    }

    static native long nativeCreate(
        String bootstrapPath,
        String luaPath,
        String luaCPath,
        Map<String, Object> hostConfiguration
    );

    private static native void nativeDestroy(long handle);

    private static native long nativeCreateStreamCancelToken();

    private static native void nativeCancelStream(long handle);

    private static native void nativeDestroyStreamCancelToken(long handle);

    private static native void nativeRegisterStreamCancelToken(
        long runtimeHandle,
        long tokenId,
        long tokenHandle
    );

    private static native void nativeUnregisterStreamCancelToken(long runtimeHandle, long tokenId);

    private static native Object nativeInvoke(
        long handle,
        String method,
        Object[] arguments,
        boolean captureResult
    );
}
