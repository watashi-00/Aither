package io.aither.sdk.client;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.chat.ChatUsage;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.EmbeddingIndexStatus;
import io.aither.sdk.retrieval.EmbeddingMigrationOptions;
import io.aither.sdk.retrieval.IndexDocumentsOptions;
import io.aither.sdk.retrieval.PruneTombstonesOptions;
import io.aither.sdk.retrieval.PruneTombstonesResult;
import io.aither.sdk.retrieval.ReindexEmbeddingsResult;
import io.aither.sdk.retrieval.RetrieveOptions;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.PersistenceStatus;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.NoSuchElementException;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.Lock;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import java.util.function.Supplier;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;
import org.jspecify.annotations.Nullable;

/**
 * Synchronous client for the local Aither Runtime, using the embedded Shim or standalone
 * HTTP(S) service.
 *
 * <p>Operations may run concurrently. Closing the client waits for in-flight
 * operations to finish and rejects operations that begin afterward.</p>
 */
public final class AitherClient implements AutoCloseable {
    public enum Mode {
        AUTO,
        SERVICE_ONLY,
        EMBEDDED_ONLY
    }

    public enum Transport {
        SERVICE,
        EMBEDDED
    }

    /**
     * HTTP error returned by the standalone service. It is an
     * {@link AitherException}: {@link #code()} is the structured
     * error code and {@link #rawCode()} the wire code the service
     * sent, preserved verbatim when this SDK does not know it yet.
     */
    public static final class ServiceException extends AitherException {
        private final int statusCode;
        private final String requestId;

        private ServiceException(
            int statusCode,
            String errorCode,
            String message,
            String requestId
        ) {
            super(errorCode, message);
            this.statusCode = statusCode;
            this.requestId = requestId;
        }

        public int statusCode() {
            return statusCode;
        }

        /** Returns the structured error code. */
        public AitherErrorCode errorCode() {
            return code();
        }

        /** Returns the wire error code exactly as the service sent it. */
        public String rawErrorCode() {
            return rawCode();
        }

        /**
         * Returns the service request ID when the response included one.
         *
         * @return response request ID, or {@code null} when the header was absent
         */
        public @Nullable String requestId() {
            return requestId;
        }
    }

    private static final TypeReference<Map<String, Object>> OBJECT_MAP =
        new TypeReference<>() {};
    private static final int MAX_BATCH_SIZE = 64;
    private static final int MAX_RESULTS = 100;

    private final Mode mode;
    private final Transport transport;
    private final AitherRuntime embeddedRuntime;
    private final boolean ownsEmbeddedRuntime;
    private final URI serviceUri;
    private final HttpClient httpClient;
    private final Duration requestTimeout;
    private final String bearerToken;
    private final String requestId;
    private final ObjectMapper objectMapper = new ObjectMapper();
    private final ReentrantReadWriteLock lifecycleLock = new ReentrantReadWriteLock(true);
    private final Set<ChatEventStream> openStreams = ConcurrentHashMap.newKeySet();
    private boolean closed;

    private AitherClient(Builder builder) {
        mode = builder.mode;
        serviceUri = builder.serviceUri;
        requestTimeout = builder.requestTimeout;
        bearerToken = builder.bearerToken;
        requestId = builder.requestId;

        if (mode == Mode.SERVICE_ONLY) {
            requireServiceUri(serviceUri);
            validateBearerTokenTransport(serviceUri, bearerToken);
            embeddedRuntime = null;
            ownsEmbeddedRuntime = false;
            transport = Transport.SERVICE;
            httpClient = createHttpClient(builder);
            return;
        }
        if (mode == Mode.EMBEDDED_ONLY) {
            if (builder.sharedEmbeddedRuntime != null) {
                embeddedRuntime = requireStartedRuntime(builder.sharedEmbeddedRuntime);
                ownsEmbeddedRuntime = false;
            } else if (builder.embeddedRuntimeFactory != null) {
                embeddedRuntime = createStartedRuntime(builder.embeddedRuntimeFactory);
                ownsEmbeddedRuntime = true;
            } else {
                throw new AitherException(
                    AitherErrorCode.INVALID_CONFIGURATION, 
                    "EMBEDDED_ONLY requires an embedded Runtime or Runtime factory"
                );
            }
            transport = Transport.EMBEDDED;
            httpClient = null;
            return;
        }

        if (builder.sharedEmbeddedRuntime != null) {
            embeddedRuntime = requireStartedRuntime(builder.sharedEmbeddedRuntime);
            ownsEmbeddedRuntime = false;
            transport = Transport.EMBEDDED;
            httpClient = null;
            return;
        }

        if (builder.embeddedRuntimeFactory != null) {
            AitherRuntime startedRuntime;
            try {
                startedRuntime = createStartedRuntime(builder.embeddedRuntimeFactory);
            } catch (LinkageError unavailable) {
                if (serviceUri == null) {
                    throw unavailable;
                }
                requireServiceUri(serviceUri);
                validateBearerTokenTransport(serviceUri, bearerToken);
                embeddedRuntime = null;
                ownsEmbeddedRuntime = false;
                transport = Transport.SERVICE;
                httpClient = createHttpClient(builder);
                return;
            }
            embeddedRuntime = startedRuntime;
            ownsEmbeddedRuntime = true;
            transport = Transport.EMBEDDED;
            httpClient = null;
            return;
        }

        requireServiceUri(serviceUri);
        validateBearerTokenTransport(serviceUri, bearerToken);
        embeddedRuntime = null;
        ownsEmbeddedRuntime = false;
        transport = Transport.SERVICE;
        httpClient = createHttpClient(builder);
    }

    public static Builder builder() {
        return new Builder();
    }

    public Mode mode() {
        return mode;
    }

    /** Returns the transport selected once when this client was built. */
    public Transport transport() {
        return transport;
    }

    /**
     * Checks whether the standalone service is live.
     *
     * @return {@code true} when the service reports {@code ok}
     */
    public boolean health() {
        return withOpenClient(() -> serviceStatus("/healthz", "ok"));
    }

    /**
     * Checks whether the standalone service can accept embedding requests.
     *
     * @return {@code true} when the service reports {@code ready}
     */
    public boolean ready() {
        return withOpenClient(() -> serviceStatus("/readyz", "ready"));
    }

    /**
     * Returns persistence status from the selected transport.
     *
     * @return immutable statuses keyed by store capability
     */
    public Map<String, PersistenceStatus> persistenceStatus() {
        return withOpenClient(() -> {
            if (transport == Transport.EMBEDDED) {
                return embeddedRuntime.persistenceStatus();
            }
            return readPersistenceStatuses(get("/v1/persistence"));
        });
    }

    /**
     * Sends a stateless chat request using the supplied conversation history.
     *
     * @param messages conversation history for this request
     * @return the normalized assistant response
     */
    public ChatResponse chat(List<ChatMessage> messages) {
        return chat(messages, ChatOptions.builder().build());
    }

    /**
     * Sends a stateless chat request with provider-specific options.
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return the normalized assistant response
     */
    public ChatResponse chat(List<ChatMessage> messages, ChatOptions options) {
        Map<String, ?> values = Objects.requireNonNull(options, "options").asMap();
        return withOpenClient(() -> chatOpen(messages, values));
    }

    private ChatResponse chatOpen(List<ChatMessage> messages, Map<String, ?> options) {
        ChatRequest request = validateChatRequest(messages, options);
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.chat(
                request.messages(),
                ChatOptions.builder().options(request.options()).build()
            );
        }
        return readChatResponse(post("/v1/chat", chatPayload(request)));
    }

    /**
     * Opens a pull-based stream for a stateless chat request.
     *
     * @param messages conversation history for this request
     * @return a stream of delta and completion events
     */
    public ChatEventStream chatStream(List<ChatMessage> messages) {
        return chatStream(messages, ChatOptions.builder().build());
    }

    /**
     * Opens a pull-based stream using provider-specific options.
     *
     * <p>For the service transport, only plain-text {@code system}, {@code user},
     * and {@code assistant} messages are supported. The service validates
     * provider options against its configured allowlist.</p>
     *
     * @param messages conversation history for this request
     * @param options provider-specific generation options
     * @return a stream of delta and completion events
     */
    public ChatEventStream chatStream(List<ChatMessage> messages, ChatOptions options) {
        Map<String, ?> values = Objects.requireNonNull(options, "options").asMap();
        return withOpenClient(() -> {
            ChatRequest request = validateChatRequest(messages, values);
            ChatEventStream delegate;
            if (transport == Transport.EMBEDDED) {
                delegate = embeddedRuntime.chatStream(
                    request.messages(),
                    ChatOptions.builder().options(request.options()).build()
                );
            } else {
                delegate = openServiceChatStream(chatPayload(request));
            }
            TrackedChatEventStream tracked = new TrackedChatEventStream(delegate);
            openStreams.add(tracked);
            return tracked;
        });
    }

    public Embedding embed(String input) {
        return withOpenClient(() -> embedOpen(input));
    }

    private Embedding embedOpen(String input) {
        Objects.requireNonNull(input, "input");
        if (input.isBlank()) {
            throw new IllegalArgumentException("input must not be blank");
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.embed(input);
        }
        JsonNode response = post("/v1/embeddings", Map.of("input", input));
        return readEmbedding(requireObjectField(response, "embedding"));
    }

    public List<Embedding> embedMany(List<String> inputs) {
        return withOpenClient(() -> embedManyOpen(inputs));
    }

    private List<Embedding> embedManyOpen(List<String> inputs) {
        Objects.requireNonNull(inputs, "inputs");
        List<String> request = List.copyOf(inputs);
        if (request.size() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "inputs must contain at most " + MAX_BATCH_SIZE + " items"
            );
        }
        for (String input : request) {
            if (input.isBlank()) {
                throw new IllegalArgumentException("inputs must not contain blank values");
            }
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.embedMany(request);
        }
        if (request.isEmpty()) {
            return List.of();
        }

        JsonNode values = requireArrayField(
            post("/v1/embeddings", Map.of("inputs", request)),
            "embeddings"
        );
        if (values.size() != request.size()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an embedding count that does not match the request"
            );
        }
        List<Embedding> embeddings = new ArrayList<>(values.size());
        for (JsonNode value : values) {
            embeddings.add(readEmbedding(value));
        }
        return List.copyOf(embeddings);
    }

    public int indexDocuments(List<Document> documents) {
        return indexDocuments(documents, IndexDocumentsOptions.defaults());
    }

    /**
     * Embeds and indexes documents, optionally splitting each document
     * into chunks first. With chunking enabled, the returned count is
     * the number of indexed chunks, which is at least the number of
     * documents.
     *
     * @param documents documents to index, at most 64
     * @param options chunking and embedding batch options
     * @return number of indexed documents, or indexed chunks when
     *     chunking is enabled
     */
    public int indexDocuments(
        List<Document> documents,
        IndexDocumentsOptions options
    ) {
        Objects.requireNonNull(options, "options");
        return withOpenClient(() -> indexDocumentsOpen(documents, options));
    }

    private int indexDocumentsOpen(
        List<Document> documents,
        IndexDocumentsOptions options
    ) {
        Objects.requireNonNull(documents, "documents");
        List<Document> request = List.copyOf(documents);
        if (request.size() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "documents must contain at most " + MAX_BATCH_SIZE + " items"
            );
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.indexDocuments(request, options);
        }

        List<Map<String, Object>> values = new ArrayList<>(request.size());
        for (Document document : request) {
            Map<String, Object> value = new LinkedHashMap<>();
            value.put("id", document.id());
            value.put("text", document.text());
            if (document.metadata() != null) {
                value.put("metadata", document.metadata());
            }
            values.add(value);
        }
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("documents", values);
        Map<String, Object> optionValues = indexDocumentsOptionsMap(options);
        if (!optionValues.isEmpty()) {
            payload.put("options", optionValues);
        }
        JsonNode response = post("/v1/documents/index", payload);
        JsonNode indexed = response.get("indexed");
        boolean chunking = options.chunking() != null;
        if (indexed == null
            || !indexed.isIntegralNumber()
            || !indexed.canConvertToInt()
            || indexed.intValue() < 0
            || (chunking
                ? indexed.intValue() < request.size()
                : indexed.intValue() != request.size())) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid indexed document count"
            );
        }
        return indexed.intValue();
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
     * Deletes documents by ID from the selected VectorStore.
     *
     * @param documentIds unique document IDs to delete
     * @return the number of deletions confirmed by the VectorStore
     */
    public int deleteDocuments(List<String> documentIds) {
        return withOpenClient(() -> deleteDocumentsOpen(documentIds));
    }

    private int deleteDocumentsOpen(List<String> documentIds) {
        Objects.requireNonNull(documentIds, "documentIds");
        List<String> request = List.copyOf(documentIds);
        if (request.size() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "documentIds must contain at most " + MAX_BATCH_SIZE + " items"
            );
        }
        if (request.stream().anyMatch(String::isBlank)) {
            throw new IllegalArgumentException("documentIds must not contain blank values");
        }
        if (request.stream().distinct().count() != request.size()) {
            throw new IllegalArgumentException("documentIds must not contain duplicates");
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.deleteDocuments(request);
        }

        JsonNode response = post("/v1/documents/delete", Map.of("ids", request));
        JsonNode deleted = response.get("deleted");
        if (deleted == null
            || !deleted.isIntegralNumber()
            || !deleted.canConvertToInt()
            || deleted.intValue() < 0
            || deleted.intValue() > request.size()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid deleted document count"
            );
        }
        return deleted.intValue();
    }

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
     * @param options result limit, between 1 and 100, optional metadata
     *     filter, and optional minimum score
     * @return immutable search results in relevance order
     */
    public List<VectorSearchResult> retrieve(
        String query,
        RetrieveOptions options
    ) {
        Objects.requireNonNull(options, "options");
        return withOpenClient(() -> retrieveOpen(query, options));
    }

    private List<VectorSearchResult> retrieveOpen(
        String query,
        RetrieveOptions options
    ) {
        Objects.requireNonNull(query, "query");
        if (query.isBlank()) {
            throw new IllegalArgumentException("query must not be blank");
        }
        if (options.limit() > MAX_RESULTS) {
            throw new IllegalArgumentException(
                "limit must be between 1 and " + MAX_RESULTS
            );
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.retrieve(query, options);
        }

        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("query", query);
        payload.put("limit", options.limit());
        if (options.filter() != null) {
            payload.put("filter", options.filter());
        }
        if (options.minScore() != null) {
            payload.put("min_score", options.minScore());
        }
        JsonNode values = requireArrayField(
            post("/v1/retrieve", payload),
            "results"
        );
        List<VectorSearchResult> results = new ArrayList<>(values.size());
        for (JsonNode value : values) {
            JsonNode documentNode = requireObjectField(value, "document");
            Document document = readDocument(documentNode);
            JsonNode score = value.get("score");
            if (score == null || !score.isNumber() || !Double.isFinite(score.doubleValue())) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned an invalid VectorStore score"
                );
            }
            results.add(new VectorSearchResult(document, score.doubleValue()));
        }
        return List.copyOf(results);
    }

    /**
     * Reports how stored entries line up with the current embedding
     * model, using the configured store in place.
     *
     * @return embedding index status
     */
    public EmbeddingIndexStatus embeddingIndexStatus() {
        return embeddingIndexStatus(EmbeddingMigrationOptions.defaults());
    }

    /**
     * Reports how stored entries line up with the current embedding
     * model. On the service transport only in-place inspection is
     * available: a source configuration carries credentials, so
     * {@code source} and {@code deleteStale} are rejected there and
     * {@code batchSize} is capped at the service batch limit.
     *
     * @param options migration options
     * @return embedding index status
     */
    public EmbeddingIndexStatus embeddingIndexStatus(
        EmbeddingMigrationOptions options
    ) {
        Objects.requireNonNull(options, "options");
        return withOpenClient(() -> {
            if (transport == Transport.EMBEDDED) {
                return embeddedRuntime.embeddingIndexStatus(options);
            }
            return readEmbeddingIndexStatus(post(
                "/v1/documents/embedding-index-status",
                embeddingMigrationPayload(options)
            ));
        });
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
     * current embedding model. On the service transport only in-place
     * reindexing is available, under the same option limits as
     * {@link #embeddingIndexStatus(EmbeddingMigrationOptions)}.
     *
     * @param options migration options
     * @return reindex outcome
     */
    public ReindexEmbeddingsResult reindexEmbeddings(
        EmbeddingMigrationOptions options
    ) {
        Objects.requireNonNull(options, "options");
        return withOpenClient(() -> {
            if (transport == Transport.EMBEDDED) {
                return embeddedRuntime.reindexEmbeddings(options);
            }
            return readReindexEmbeddingsResult(post(
                "/v1/documents/reindex",
                embeddingMigrationPayload(options)
            ));
        });
    }

    /**
     * Prunes tombstones older than the configured retention window
     * in the selected VectorStore.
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
        Objects.requireNonNull(options, "options");
        return withOpenClient(() -> {
            if (transport == Transport.EMBEDDED) {
                return embeddedRuntime.pruneTombstones(options);
            }
            Map<String, Object> values = new LinkedHashMap<>();
            if (options.retentionSeconds() != null) {
                values.put(
                    "retention_seconds", options.retentionSeconds());
            }
            if (options.nowEpochSeconds() != null) {
                values.put(
                    "now_epoch_seconds", options.nowEpochSeconds());
            }
            JsonNode response = post(
                "/v1/documents/prune-tombstones",
                Map.of("options", values));
            return new PruneTombstonesResult(
                requireNonNegativeLong(response, "pruned"),
                requireNonNegativeLong(response, "backfilled"));
        });
    }

    private static Map<String, Object> embeddingMigrationPayload(
        EmbeddingMigrationOptions options
    ) {
        if (options.source() != null || options.deleteStale()) {
            throw new IllegalArgumentException(
                "source and deleteStale are not supported by the "
                    + "standalone service; migrate from a source store "
                    + "through the embedded Runtime"
            );
        }
        if (options.batchSize() != null
            && options.batchSize() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "batchSize must be between 1 and " + MAX_BATCH_SIZE
                    + " for the standalone service"
            );
        }
        Map<String, Object> values = new LinkedHashMap<>();
        if (options.batchSize() != null) {
            values.put("batch_size", options.batchSize());
        }
        if (options.model() != null) {
            values.put("model", options.model());
            values.put("dimensions", options.dimensions());
        }
        return Map.of("options", values);
    }

    private static EmbeddingIndexStatus readEmbeddingIndexStatus(
        JsonNode response
    ) {
        JsonNode staleModelsNode = requireArrayField(response, "stale_models");
        List<EmbeddingIndexStatus.StaleModel> staleModels =
            new ArrayList<>(staleModelsNode.size());
        for (JsonNode entry : staleModelsNode) {
            staleModels.add(new EmbeddingIndexStatus.StaleModel(
                requireTextField(entry, "model"),
                requirePositiveIntField(entry, "dimensions"),
                requireNonNegativeLong(entry, "count")
            ));
        }
        JsonNode accepts = response.get("target_accepts_dimensions");
        if (accepts == null || !accepts.isBoolean()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid "
                    + "target_accepts_dimensions field"
            );
        }
        return new EmbeddingIndexStatus(
            requireTextField(response, "model"),
            requirePositiveIntField(response, "dimensions"),
            requireNonNegativeLong(response, "total"),
            requireNonNegativeLong(response, "matching"),
            requireNonNegativeLong(response, "stale"),
            requireNonNegativeLong(response, "tombstones"),
            staleModels,
            optionalPositiveIntField(response, "store_dimensions"),
            accepts.booleanValue()
        );
    }

    private static ReindexEmbeddingsResult readReindexEmbeddingsResult(
        JsonNode response
    ) {
        return new ReindexEmbeddingsResult(
            requireTextField(response, "model"),
            requirePositiveIntField(response, "dimensions"),
            requireNonNegativeLong(response, "scanned"),
            requireNonNegativeLong(response, "reindexed"),
            requireNonNegativeLong(response, "skipped_matching"),
            requireNonNegativeLong(response, "skipped_tombstoned"),
            requireNonNegativeLong(response, "deleted_stale")
        );
    }

    private static String requireTextField(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || !value.isTextual() || value.textValue().isBlank()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid field '" + field + "'"
            );
        }
        return value.textValue();
    }

    private static int requirePositiveIntField(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || !value.isIntegralNumber()
            || !value.canConvertToInt() || value.intValue() <= 0) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid field '" + field + "'"
            );
        }
        return value.intValue();
    }

    private static Integer optionalPositiveIntField(
        JsonNode object,
        String field
    ) {
        JsonNode value = object.get(field);
        if (value == null || value.isNull()) {
            return null;
        }
        return requirePositiveIntField(object, field);
    }

    @Override
    public void close() {
        Lock writeLock = lifecycleLock.writeLock();
        writeLock.lock();
        try {
            if (closed) {
                return;
            }
            closed = true;
            List<RuntimeException> failures = new ArrayList<>();
            for (ChatEventStream stream : List.copyOf(openStreams)) {
                try {
                    stream.close();
                } catch (RuntimeException error) {
                    failures.add(error);
                }
            }
            if (embeddedRuntime != null && ownsEmbeddedRuntime) {
                try {
                    embeddedRuntime.close();
                } catch (RuntimeException error) {
                    failures.add(error);
                }
            }
            if (!failures.isEmpty()) {
                AitherException failure =
                    new AitherException(
                        AitherErrorCode.INTERNAL_ERROR, "Aither client shutdown failed");
                failures.forEach(failure::addSuppressed);
                throw failure;
            }
        } finally {
            writeLock.unlock();
        }
    }

    private ChatEventStream openServiceChatStream(Map<String, Object> payload) {
        byte[] requestBody;
        try {
            requestBody = objectMapper.writeValueAsBytes(payload);
        } catch (JsonProcessingException error) {
            throw new AitherException(
                AitherErrorCode.SERVICE_ERROR, "Could not encode Aither service request", error);
        }
        HttpRequest request = requestBuilder("/v1/chat/stream")
            .header("Accept", "text/event-stream")
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofByteArray(requestBody))
            .build();

        HttpResponse<InputStream> response;
        try {
            response = httpClient.send(
                request,
                HttpResponse.BodyHandlers.ofInputStream()
            );
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new AitherException(
                AitherErrorCode.CANCELLED, "Interrupted while calling the Aither service", error);
        } catch (IOException error) {
            throw serviceConnectionFailure(error);
        }

        InputStream body = response.body();
        if (response.statusCode() < 200 || response.statusCode() >= 300) {
            try (body) {
                byte[] bytes = body.readAllBytes();
                throw serviceException(
                    response.statusCode(),
                    response.headers().firstValue("X-Request-ID").orElse(null),
                    bytes
                );
            } catch (IOException error) {
                throw new AitherException(AitherErrorCode.SERVICE_ERROR, 
                    "Could not read Aither service error response",
                    error
                );
            }
        }
        String contentType = response.headers().firstValue("Content-Type").orElse("");
        if (!contentType.toLowerCase(Locale.ROOT).startsWith("text/event-stream")) {
            try {
                body.close();
            } catch (IOException error) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned an invalid chat stream response",
                    error
                );
            }
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid chat stream content type"
            );
        }
        return new ServiceChatEventStream(
            body,
            response.headers().firstValue("X-Request-ID").orElse(null)
        );
    }

    private ChatRequest validateChatRequest(
        List<ChatMessage> messages,
        Map<String, ?> options
    ) {
        Objects.requireNonNull(messages, "messages");
        Objects.requireNonNull(options, "options");
        List<ChatMessage> messageCopy = List.copyOf(messages);
        Map<String, Object> optionCopy = new LinkedHashMap<>();
        for (Map.Entry<String, ?> entry : options.entrySet()) {
            String name = Objects.requireNonNull(entry.getKey(), "option name");
            if (name.isBlank()) {
                throw new IllegalArgumentException("Option name must not be blank");
            }
            if (name.startsWith("_aither_")) {
                throw new IllegalArgumentException(
                    "Option keys beginning with _aither_ are reserved for the Aither Runtime"
                );
            }
            optionCopy.put(name, Objects.requireNonNull(entry.getValue(), "option value"));
        }

        if (transport == Transport.SERVICE) {
            if (messageCopy.isEmpty() || messageCopy.size() > 128) {
                throw new IllegalArgumentException(
                    "Service chat requires between 1 and 128 messages"
                );
            }
            long messageBytes = 0;
            for (ChatMessage message : messageCopy) {
                if (message.role() == ChatMessage.Role.TOOL) {
                    throw new IllegalArgumentException(
                        "Service chat supports only system, user, and assistant roles"
                    );
                }
                if (!(message.content() instanceof String content)) {
                    throw new IllegalArgumentException(
                        "Service chat message content must be plain text"
                    );
                }
                messageBytes += content.getBytes(StandardCharsets.UTF_8).length;
                if (messageBytes > 256 * 1024) {
                    throw new IllegalArgumentException(
                        "Service chat messages exceed the maximum aggregate content size"
                    );
                }
            }
        }
        return new ChatRequest(messageCopy, Map.copyOf(optionCopy));
    }

    private Map<String, Object> chatPayload(ChatRequest request) {
        List<Map<String, Object>> messages = new ArrayList<>(request.messages().size());
        for (ChatMessage message : request.messages()) {
            messages.add(Map.of("role", message.role().wireName(), "content", message.content()));
        }
        return Map.of("messages", messages, "options", request.options());
    }

    private ChatResponse readChatResponse(JsonNode response) {
        JsonNode message = requireObjectField(response, "message");
        JsonNode role = message.get("role");
        JsonNode content = message.get("content");
        JsonNode model = response.get("model");
        if (role == null || !role.isTextual() || !role.textValue().equals("assistant")) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned a chat response without an assistant message"
            );
        }
        if (content == null || !content.isTextual()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned a chat response with invalid content"
            );
        }
        if (model == null || !model.isTextual() || model.textValue().isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service chat response is missing its model");
        }
        String finishReason = null;
        JsonNode finishReasonNode = response.get("finish_reason");
        if (finishReasonNode != null && !finishReasonNode.isNull()) {
            if (!finishReasonNode.isTextual()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned an invalid chat finish reason"
                );
            }
            finishReason = finishReasonNode.textValue();
        }
        ChatUsage usage = null;
        JsonNode usageNode = response.get("usage");
        if (usageNode != null && !usageNode.isNull()) {
            if (!usageNode.isObject()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service returned invalid chat usage");
            }
            usage = new ChatUsage(
                optionalNonNegativeLong(usageNode, "prompt_tokens"),
                optionalNonNegativeLong(usageNode, "completion_tokens"),
                optionalNonNegativeLong(usageNode, "total_tokens")
            );
        }
        // The standalone service rejects response_format and max_repairs, so
        // its responses never carry a schema-validated parsed value.
        return new ChatResponse(
            new ChatMessage(
                ChatMessage.Role.fromWireName(role.textValue()),
                content.textValue()),
            model.textValue(),
            finishReason,
            usage,
            null
        );
    }

    private static Long optionalNonNegativeLong(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || value.isNull()) {
            return null;
        }
        if (!value.isIntegralNumber()
            || !value.canConvertToLong()
            || value.longValue() < 0) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid chat usage field '" + field + "'"
            );
        }
        return value.longValue();
    }

    private ServiceException serviceException(
        int statusCode,
        String responseRequestId,
        byte[] body
    ) {
        try {
            JsonNode response = objectMapper.readTree(body);
            JsonNode error = response == null ? null : response.path("error");
            JsonNode errorCode = error == null ? null : error.path("code");
            JsonNode errorMessage = error == null ? null : error.path("message");
            String code = errorCode != null && errorCode.isTextual()
                ? errorCode.textValue()
                : "http_error";
            String message = errorMessage != null && errorMessage.isTextual()
                ? errorMessage.textValue()
                : "Aither service returned HTTP " + statusCode;
            return new ServiceException(statusCode, code, message, responseRequestId);
        } catch (IOException error) {
            return new ServiceException(
                statusCode,
                "http_error",
                "Aither service returned HTTP " + statusCode,
                responseRequestId
            );
        }
    }

    private record ChatRequest(
        List<ChatMessage> messages,
        Map<String, Object> options
    ) {}

    private final class TrackedChatEventStream implements ChatEventStream {
        private final ChatEventStream delegate;
        private final AtomicBoolean streamClosed = new AtomicBoolean();

        private TrackedChatEventStream(ChatEventStream delegate) {
            this.delegate = delegate;
        }

        @Override
        public Iterator<ChatStreamEvent> iterator() {
            return this;
        }

        @Override
        public boolean hasNext() {
            if (streamClosed.get()) {
                return false;
            }
            try {
                boolean available = delegate.hasNext();
                if (!available) {
                    close();
                }
                return available;
            } catch (RuntimeException error) {
                try {
                    close();
                } catch (RuntimeException closeError) {
                    error.addSuppressed(closeError);
                }
                throw error;
            }
        }

        @Override
        public ChatStreamEvent next() {
            if (!hasNext()) {
                throw new NoSuchElementException();
            }
            try {
                ChatStreamEvent event = delegate.next();
                if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                    close();
                }
                return event;
            } catch (RuntimeException error) {
                try {
                    close();
                } catch (RuntimeException closeError) {
                    error.addSuppressed(closeError);
                }
                throw error;
            }
        }

        @Override
        public void close() {
            if (!streamClosed.compareAndSet(false, true)) {
                return;
            }
            try {
                delegate.close();
            } finally {
                openStreams.remove(this);
            }
        }
    }

    private final class ServiceChatEventStream implements ChatEventStream {
        private final InputStream body;
        private final BufferedReader reader;
        private final String responseRequestId;
        private final AtomicBoolean streamClosed = new AtomicBoolean();
        private final AtomicBoolean bodyClosed = new AtomicBoolean();
        private volatile boolean terminal;
        private ChatStreamEvent nextEvent;
        private String eventName = "message";
        private final StringBuilder data = new StringBuilder();

        private ServiceChatEventStream(InputStream body, String responseRequestId) {
            this.body = body;
            reader = new BufferedReader(
                new InputStreamReader(body, StandardCharsets.UTF_8)
            );
            this.responseRequestId = responseRequestId;
        }

        @Override
        public Iterator<ChatStreamEvent> iterator() {
            return this;
        }

        @Override
        public boolean hasNext() {
            if (nextEvent != null) {
                return true;
            }
            if (streamClosed.get() || terminal) {
                return false;
            }
            try {
                while (true) {
                    String line = reader.readLine();
                    if (line == null) {
                        if (data.length() > 0) {
                            ChatStreamEvent event = dispatchEvent();
                            if (event != null) {
                                nextEvent = event;
                                return true;
                            }
                        }
                        throw new AitherException(
                            AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                            "Aither service chat stream ended without a completed event"
                        );
                    }
                    if (line.isEmpty()) {
                        ChatStreamEvent event = dispatchEvent();
                        if (event != null) {
                            nextEvent = event;
                            return true;
                        }
                    } else if (line.startsWith("event:")) {
                        eventName = line.substring(6).trim();
                    } else if (line.startsWith("data:")) {
                        if (data.length() > 0) {
                            data.append('\n');
                        }
                        String value = line.substring(5);
                        data.append(value.startsWith(" ") ? value.substring(1) : value);
                    }
                }
            } catch (IOException error) {
                throw closeAfterFailure(
                    new AitherException(AitherErrorCode.SERVICE_ERROR, 
                        "Could not read Aither service chat stream",
                        error
                    )
                );
            } catch (RuntimeException error) {
                throw closeAfterFailure(error);
            }
        }

        private ChatStreamEvent dispatchEvent() {
            if (data.length() == 0) {
                eventName = "message";
                return null;
            }
            String payload = data.toString();
            String type = eventName;
            data.setLength(0);
            eventName = "message";
            JsonNode value;
            try {
                value = objectMapper.readTree(payload);
            } catch (IOException error) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned invalid chat stream JSON",
                    error
                );
            }
            if (value == null || !value.isObject()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned an invalid chat stream event"
                );
            }
            if (type.equals("delta")) {
                JsonNode content = value.get("content");
                if (content == null || !content.isTextual()) {
                    throw new AitherException(
                        AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                        "Aither service returned a delta without text content"
                    );
                }
                return new ChatStreamEvent(
                    ChatStreamEvent.Type.DELTA, content.textValue(), null);
            }
            if (type.equals("completed")) {
                ChatResponse response = readChatResponse(value);
                terminal = true;
                closeBody();
                return new ChatStreamEvent(
                    ChatStreamEvent.Type.COMPLETED, null, response);
            }
            if (type.equals("error")) {
                JsonNode error = value.path("error");
                JsonNode code = error.path("code");
                JsonNode message = error.path("message");
                throw new ServiceException(
                    502,
                    code.isTextual() ? code.textValue() : "upstream_error",
                    message.isTextual()
                        ? message.textValue()
                        : "Aither service chat stream failed",
                    responseRequestId
                );
            }
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an unsupported chat stream event"
            );
        }

        private RuntimeException closeAfterFailure(RuntimeException failure) {
            try {
                close();
            } catch (RuntimeException closeError) {
                failure.addSuppressed(closeError);
            }
            return failure;
        }

        private void closeBody() {
            if (!bodyClosed.compareAndSet(false, true)) {
                return;
            }
            try {
                // Close the socket-backed stream directly so a concurrent readLine()
                // can be interrupted without waiting for BufferedReader's monitor.
                body.close();
            } catch (IOException error) {
                throw new AitherException(AitherErrorCode.SERVICE_ERROR, 
                    "Could not close Aither service chat stream",
                    error
                );
            }
        }

        @Override
        public ChatStreamEvent next() {
            if (!hasNext()) {
                throw new NoSuchElementException();
            }
            ChatStreamEvent event = nextEvent;
            nextEvent = null;
            return event;
        }

        @Override
        public void close() {
            if (!streamClosed.compareAndSet(false, true)) {
                return;
            }
            closeBody();
        }
    }

    private JsonNode post(String path, Object payload) {
        byte[] requestBody;
        try {
            requestBody = objectMapper.writeValueAsBytes(payload);
        } catch (JsonProcessingException error) {
            throw new AitherException(
                AitherErrorCode.SERVICE_ERROR, "Could not encode Aither service request", error);
        }

        HttpRequest request = requestBuilder(path)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofByteArray(requestBody))
            .build();
        return send(request);
    }

    private JsonNode get(String path) {
        return send(requestBuilder(path).GET().build());
    }

    private HttpRequest.Builder requestBuilder(String path) {
        HttpRequest.Builder requestBuilder = HttpRequest.newBuilder(serviceUri.resolve(path))
            .timeout(requestTimeout)
            .header("Accept", "application/json");
        if (bearerToken != null) {
            requestBuilder.header("Authorization", "Bearer " + bearerToken);
        }
        if (requestId != null) {
            requestBuilder.header("X-Request-ID", requestId);
        }
        return requestBuilder;
    }

    private AitherException serviceConnectionFailure(IOException error) {
        String host = serviceUri.getHost();
        String target = serviceUri.getPort() >= 0
            ? host + ":" + serviceUri.getPort()
            : host;
        return new AitherException(AitherErrorCode.SERVICE_UNAVAILABLE, 
            "Could not connect to the Aither service at " + target
                + ". Check that the service is running and reachable, "
                + "and that serviceUri points at it, then retry.",
            error
        );
    }

    private JsonNode send(HttpRequest request) {
        HttpResponse<byte[]> response;
        try {
            response = httpClient.send(request, HttpResponse.BodyHandlers.ofByteArray());
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new AitherException(
                AitherErrorCode.CANCELLED, "Interrupted while calling the Aither service", error);
        } catch (IOException error) {
            throw serviceConnectionFailure(error);
        }

        JsonNode responseBody;
        try {
            responseBody = objectMapper.readTree(response.body());
        } catch (IOException error) {
            if (response.statusCode() < 200 || response.statusCode() >= 300) {
                throw new ServiceException(
                    response.statusCode(),
                    "http_error",
                    "Aither service returned HTTP " + response.statusCode(),
                    response.headers().firstValue("X-Request-ID").orElse(null)
                );
            }
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service returned invalid JSON", error);
        }

        if (response.statusCode() < 200 || response.statusCode() >= 300) {
            JsonNode error = responseBody == null ? null : responseBody.path("error");
            JsonNode errorCode = error == null ? null : error.path("code");
            JsonNode errorMessage = error == null ? null : error.path("message");
            String code = errorCode != null && errorCode.isTextual()
                ? errorCode.textValue()
                : "http_error";
            String message = errorMessage != null && errorMessage.isTextual()
                ? errorMessage.textValue()
                : "Aither service returned HTTP " + response.statusCode();
            throw new ServiceException(
                response.statusCode(),
                code,
                message,
                response.headers().firstValue("X-Request-ID").orElse(null)
            );
        }
        if (responseBody == null || !responseBody.isObject()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service response must be a JSON object");
        }
        return responseBody;
    }

    private boolean serviceStatus(String path, String expectedStatus) {
        if (transport != Transport.SERVICE) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "Health checks are only available for the service transport"
            );
        }
        JsonNode response = get(path);
        JsonNode status = response.get("status");
        if (status == null || !status.isTextual()
            || !expectedStatus.equals(status.textValue())) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid status from " + path
            );
        }
        return true;
    }

    private Map<String, PersistenceStatus> readPersistenceStatuses(JsonNode response) {
        JsonNode stores = requireObjectField(response, "stores");
        Map<String, PersistenceStatus> statuses = new LinkedHashMap<>();
        var entries = stores.fields();
        while (entries.hasNext()) {
            Map.Entry<String, JsonNode> entry = entries.next();
            if (entry.getKey().isBlank()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned a blank persistence capability"
                );
            }
            JsonNode status = entry.getValue();
            if (!status.isObject()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned an invalid persistence status"
                );
            }
            long pending = requireNonNegativeLong(status, "pending");
            long failed = requireNonNegativeLong(status, "failed");
            if (failed > pending) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service returned inconsistent persistence counts"
                );
            }
            statuses.put(
                entry.getKey(),
                new PersistenceStatus(
                    pending,
                    failed,
                    optionalPositiveLong(status, "oldest_pending_sequence"),
                    optionalString(status, "last_error"),
                    requireNonNegativeLong(status, "bytes"),
                    optionalPositiveLong(status, "max_bytes")
                )
            );
        }
        return Map.copyOf(statuses);
    }

    private static long requireNonNegativeLong(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || !value.isIntegralNumber()
            || !value.canConvertToLong() || value.longValue() < 0) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid field '" + field + "'"
            );
        }
        return value.longValue();
    }

    private static String optionalString(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || value.isNull()) {
            return null;
        }
        if (!value.isTextual()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid persistence field '" + field + "'"
            );
        }
        return value.textValue();
    }

    private static Long optionalPositiveLong(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || value.isNull()) {
            return null;
        }
        if (!value.isIntegralNumber() || !value.canConvertToLong()
            || value.longValue() <= 0) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service returned an invalid persistence field '" + field + "'"
            );
        }
        return value.longValue();
    }

    private Embedding readEmbedding(JsonNode value) {
        JsonNode model = value.get("model");
        JsonNode dimensions = value.get("dimensions");
        JsonNode vectorNode = value.get("vector");
        if (model == null || !model.isTextual() || model.textValue().isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service embedding is missing its model");
        }
        if (dimensions == null
            || !dimensions.isIntegralNumber()
            || !dimensions.canConvertToInt()
            || dimensions.intValue() <= 0) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service embedding has invalid dimensions");
        }
        if (vectorNode == null || !vectorNode.isArray()
            || vectorNode.size() != dimensions.intValue()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service embedding has an invalid vector");
        }

        List<Double> vector = new ArrayList<>(vectorNode.size());
        for (JsonNode component : vectorNode) {
            if (!component.isNumber() || !Double.isFinite(component.doubleValue())) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service embedding vector contains a non-finite value"
                );
            }
            vector.add(component.doubleValue());
        }
        return new Embedding(model.textValue(), vector);
    }

    private Document readDocument(JsonNode value) {
        JsonNode id = value.get("id");
        JsonNode text = value.get("text");
        if (id == null || !id.isTextual() || id.textValue().isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service document is missing its id");
        }
        if (text == null || !text.isTextual() || text.textValue().isBlank()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither service document is missing its text");
        }
        JsonNode metadataNode = value.get("metadata");
        Map<String, Object> metadata = null;
        if (metadataNode != null && !metadataNode.isNull()) {
            if (!metadataNode.isObject()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither service document metadata must be a JSON object"
                );
            }
            metadata = objectMapper.convertValue(metadataNode, OBJECT_MAP);
        }
        return new Document(id.textValue(), text.textValue(), metadata);
    }

    private static JsonNode requireObjectField(JsonNode value, String field) {
        JsonNode result = value.get(field);
        if (result == null || !result.isObject()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service response is missing object field '" + field + "'"
            );
        }
        return result;
    }

    private static JsonNode requireArrayField(JsonNode value, String field) {
        JsonNode result = value.get(field);
        if (result == null || !result.isArray()) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither service response is missing array field '" + field + "'"
            );
        }
        return result;
    }

    private void ensureOpen() {
        if (closed) {
            throw new AitherException(
                AitherErrorCode.RUNTIME_CLOSED, "Aither client has been closed");
        }
    }

    private <T> T withOpenClient(Supplier<T> operation) {
        Lock readLock = lifecycleLock.readLock();
        readLock.lock();
        try {
            ensureOpen();
            return operation.get();
        } finally {
            readLock.unlock();
        }
    }

    private static HttpClient createHttpClient(Builder builder) {
        HttpClient.Builder httpClientBuilder = HttpClient.newBuilder()
            .connectTimeout(builder.connectTimeout)
            .version(HttpClient.Version.HTTP_1_1);
        if (builder.sslContext != null) {
            httpClientBuilder.sslContext(builder.sslContext);
        }
        SSLParameters sslParameters = builder.sslParameters == null
            ? new SSLParameters()
            : copySslParameters(builder.sslParameters);
        sslParameters.setEndpointIdentificationAlgorithm("HTTPS");
        return httpClientBuilder.sslParameters(sslParameters).build();
    }

    private static SSLParameters copySslParameters(SSLParameters source) {
        SSLParameters copy = new SSLParameters();
        String[] cipherSuites = source.getCipherSuites();
        if (cipherSuites != null) {
            copy.setCipherSuites(cipherSuites.clone());
        }
        String[] protocols = source.getProtocols();
        if (protocols != null) {
            copy.setProtocols(protocols.clone());
        }
        copy.setAlgorithmConstraints(source.getAlgorithmConstraints());
        copy.setEndpointIdentificationAlgorithm(
            source.getEndpointIdentificationAlgorithm()
        );
        if (source.getNeedClientAuth()) {
            copy.setNeedClientAuth(true);
        } else if (source.getWantClientAuth()) {
            copy.setWantClientAuth(true);
        }
        copy.setUseCipherSuitesOrder(source.getUseCipherSuitesOrder());
        if (source.getServerNames() != null) {
            copy.setServerNames(new ArrayList<>(source.getServerNames()));
        }
        if (source.getSNIMatchers() != null) {
            copy.setSNIMatchers(new ArrayList<>(source.getSNIMatchers()));
        }
        copy.setEnableRetransmissions(source.getEnableRetransmissions());
        copy.setMaximumPacketSize(source.getMaximumPacketSize());
        copy.setApplicationProtocols(source.getApplicationProtocols().clone());
        return copy;
    }

    private static AitherRuntime createStartedRuntime(
        Supplier<AitherRuntime> runtimeFactory
    ) {
        AitherRuntime runtime = null;
        try {
            runtime = Objects.requireNonNull(
                runtimeFactory.get(),
                "embedded Runtime factory returned null"
            );
            runtime.start();
            return runtime;
        } catch (RuntimeException | LinkageError error) {
            if (runtime != null) {
                try {
                    runtime.close();
                } catch (RuntimeException | LinkageError cleanupError) {
                    error.addSuppressed(cleanupError);
                }
            }
            throw error;
        }
    }

    private static AitherRuntime requireStartedRuntime(AitherRuntime runtime) {
        Objects.requireNonNull(runtime, "runtime");
        if (!runtime.isStarted() || runtime.isClosed()) {
            throw new AitherException(AitherErrorCode.INVALID_CONFIGURATION, 
                "A supplied embedded Runtime must already be started and open"
            );
        }
        return runtime;
    }

    private static void validateBearerTokenTransport(URI serviceUri, String bearerToken) {
        if (bearerToken == null
            || "https".equalsIgnoreCase(serviceUri.getScheme())
            || ("http".equalsIgnoreCase(serviceUri.getScheme())
                && isLoopbackHost(serviceUri.getHost()))) {
            return;
        }
        throw new IllegalArgumentException(
            "Bearer tokens may only be sent over HTTPS or loopback HTTP"
        );
    }

    private static boolean isLoopbackHost(String host) {
        if (host == null) {
            return false;
        }
        String normalized = host;
        if (normalized.startsWith("[") && normalized.endsWith("]")) {
            normalized = normalized.substring(1, normalized.length() - 1);
        }
        if (normalized.equalsIgnoreCase("localhost")) {
            return true;
        }
        if (normalized.indexOf(':') >= 0) {
            try {
                return InetAddress.getByName(normalized).isLoopbackAddress();
            } catch (UnknownHostException error) {
                return false;
            }
        }
        String[] octets = normalized.split("\\.", -1);
        if (octets.length != 4) {
            return false;
        }
        int firstOctet = -1;
        for (int index = 0; index < octets.length; index++) {
            String octet = octets[index];
            if (octet.isEmpty() || octet.length() > 3
                || (octet.length() > 1 && octet.charAt(0) == '0')) {
                return false;
            }
            for (int digit = 0; digit < octet.length(); digit++) {
                if (octet.charAt(digit) < '0' || octet.charAt(digit) > '9') {
                    return false;
                }
            }
            try {
                int value = Integer.parseInt(octet);
                if (value < 0 || value > 255) {
                    return false;
                }
                if (index == 0) {
                    firstOctet = value;
                }
            } catch (NumberFormatException error) {
                return false;
            }
        }
        return firstOctet == 127;
    }

    private static void requireServiceUri(URI uri) {
        if (uri == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_CONFIGURATION, "Aither service URI is required for this mode");
        }
    }

    public static final class Builder {
        private Mode mode = Mode.AUTO;
        private URI serviceUri;
        private Supplier<AitherRuntime> embeddedRuntimeFactory;
        private AitherRuntime sharedEmbeddedRuntime;
        private Duration connectTimeout = Duration.ofSeconds(2);
        private Duration requestTimeout = Duration.ofSeconds(30);
        private String bearerToken;
        private String requestId;
        private SSLContext sslContext;
        private SSLParameters sslParameters;

        private Builder() {}

        public Builder mode(Mode mode) {
            this.mode = Objects.requireNonNull(mode, "mode");
            return this;
        }

        public Builder serviceUri(URI serviceUri) {
            Objects.requireNonNull(serviceUri, "serviceUri");
            String scheme = serviceUri.getScheme();
            boolean supportedScheme = "http".equalsIgnoreCase(scheme)
                || "https".equalsIgnoreCase(scheme);
            if (!supportedScheme
                || serviceUri.getHost() == null
                || serviceUri.getUserInfo() != null
                || serviceUri.getQuery() != null
                || serviceUri.getFragment() != null
                || (serviceUri.getPath() != null
                    && !serviceUri.getPath().isEmpty()
                    && !serviceUri.getPath().equals("/"))
                || serviceUri.getPort() == 0
                || serviceUri.getPort() > 65535) {
                throw new IllegalArgumentException(
                    "Service URI must be an HTTP or HTTPS endpoint without credentials, query, or fragment"
                );
            }
            this.serviceUri = serviceUri;
            return this;
        }

        public Builder serviceUri(String serviceUri) {
            Objects.requireNonNull(serviceUri, "serviceUri");
            try {
                return serviceUri(URI.create(serviceUri));
            } catch (IllegalArgumentException error) {
                throw new IllegalArgumentException("Invalid Aither service URI", error);
            }
        }

        /**
         * Supplies an embedded Runtime lazily so AUTO can use HTTP if the Shim cannot load.
         */
        public Builder embeddedRuntime(Supplier<AitherRuntime> runtimeFactory) {
            this.embeddedRuntimeFactory = Objects.requireNonNull(runtimeFactory, "runtimeFactory");
            sharedEmbeddedRuntime = null;
            return this;
        }

        /**
         * Uses an already-started Runtime without taking ownership of its lifecycle.
         *
         * @param runtime started Runtime owned by the caller
         * @return this builder
         */
        public Builder embeddedRuntime(AitherRuntime runtime) {
            sharedEmbeddedRuntime = Objects.requireNonNull(runtime, "runtime");
            embeddedRuntimeFactory = null;
            return this;
        }

        public Builder connectTimeout(Duration connectTimeout) {
            this.connectTimeout = requirePositiveDuration(connectTimeout, "connectTimeout");
            return this;
        }

        public Builder requestTimeout(Duration requestTimeout) {
            this.requestTimeout = requirePositiveDuration(requestTimeout, "requestTimeout");
            return this;
        }

        /**
         * Configures the SSL context used for HTTPS service connections.
         *
         * @param sslContext SSL context with the desired trust roots and optional client keys
         * @return this builder
         */
        public Builder sslContext(SSLContext sslContext) {
            this.sslContext = Objects.requireNonNull(sslContext, "sslContext");
            return this;
        }

        /**
         * Configures TLS parameters; HTTPS hostname verification is always enabled.
         *
         * @param sslParameters TLS parameters to copy
         * @return this builder
         */
        public Builder sslParameters(SSLParameters sslParameters) {
            this.sslParameters = copySslParameters(
                Objects.requireNonNull(sslParameters, "sslParameters")
            );
            return this;
        }

        /**
         * Configures the bearer token sent with HTTP service requests.
         *
         * @param bearerToken the bearer token; it is not included in diagnostics
         * @return this builder
         */
        public Builder bearerToken(String bearerToken) {
            Objects.requireNonNull(bearerToken, "bearerToken");
            if (bearerToken.length() < 32 || bearerToken.length() > 1024) {
                throw new IllegalArgumentException(
                    "bearerToken must be between 32 and 1024 characters");
            }
            if (!bearerToken.matches("[A-Za-z0-9._~+/-]+=*")) {
                throw new IllegalArgumentException("bearerToken must use the HTTP bearer-token format");
            }
            this.bearerToken = bearerToken;
            return this;
        }

        /**
         * Sets the optional {@code X-Request-ID} header sent with service requests.
         *
         * @param requestId request correlation identifier
         * @return this builder
         */
        public Builder requestId(String requestId) {
            Objects.requireNonNull(requestId, "requestId");
            if (requestId.length() > 128
                || !requestId.matches("[A-Za-z0-9._:-]+")) {
                throw new IllegalArgumentException(
                    "requestId must contain 1 to 128 safe identifier characters"
                );
            }
            this.requestId = requestId;
            return this;
        }

        public AitherClient build() {
            return new AitherClient(this);
        }

        private static Duration requirePositiveDuration(Duration value, String name) {
            Objects.requireNonNull(value, name);
            if (value.isZero() || value.isNegative()) {
                throw new IllegalArgumentException(name + " must be positive");
            }
            return value;
        }
    }
}
