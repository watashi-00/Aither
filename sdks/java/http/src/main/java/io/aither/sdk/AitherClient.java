package io.aither.sdk;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.locks.Lock;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import java.util.function.Supplier;

/**
 * Client for the local Aither Runtime, using the embedded Shim or standalone HTTP service.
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

    /** HTTP error returned by the standalone service. */
    public static final class ServiceException extends RuntimeException {
        private final int statusCode;
        private final String errorCode;

        private ServiceException(int statusCode, String errorCode, String message) {
            super(message);
            this.statusCode = statusCode;
            this.errorCode = errorCode;
        }

        public int statusCode() {
            return statusCode;
        }

        public String errorCode() {
            return errorCode;
        }
    }

    private static final TypeReference<Map<String, Object>> OBJECT_MAP =
        new TypeReference<>() {};
    private static final int MAX_BATCH_SIZE = 64;
    private static final int MAX_RESULTS = 100;

    private final Mode mode;
    private final Transport transport;
    private final AitherRuntime embeddedRuntime;
    private final URI serviceUri;
    private final HttpClient httpClient;
    private final Duration requestTimeout;
    private final ObjectMapper objectMapper = new ObjectMapper();
    private final ReentrantReadWriteLock lifecycleLock = new ReentrantReadWriteLock(true);
    private boolean closed;

    private AitherClient(Builder builder) {
        mode = builder.mode;
        serviceUri = builder.serviceUri;
        requestTimeout = builder.requestTimeout;

        if (mode == Mode.SERVICE_ONLY) {
            requireServiceUri(serviceUri);
            embeddedRuntime = null;
            transport = Transport.SERVICE;
            httpClient = createHttpClient(builder.connectTimeout);
            return;
        }
        if (mode == Mode.EMBEDDED_ONLY) {
            if (builder.embeddedRuntimeFactory == null) {
                throw new IllegalStateException(
                    "EMBEDDED_ONLY requires an embedded Runtime factory"
                );
            }
            embeddedRuntime = createStartedRuntime(builder.embeddedRuntimeFactory);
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
                embeddedRuntime = null;
                transport = Transport.SERVICE;
                httpClient = createHttpClient(builder.connectTimeout);
                return;
            }
            embeddedRuntime = startedRuntime;
            transport = Transport.EMBEDDED;
            httpClient = null;
            return;
        }

        requireServiceUri(serviceUri);
        embeddedRuntime = null;
        transport = Transport.SERVICE;
        httpClient = createHttpClient(builder.connectTimeout);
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

    public AitherRuntime.Embedding embed(String input) {
        return withOpenClient(() -> embedOpen(input));
    }

    private AitherRuntime.Embedding embedOpen(String input) {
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

    public List<AitherRuntime.Embedding> embedMany(List<String> inputs) {
        return withOpenClient(() -> embedManyOpen(inputs));
    }

    private List<AitherRuntime.Embedding> embedManyOpen(List<String> inputs) {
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
            throw new IllegalStateException(
                "Aither service returned an embedding count that does not match the request"
            );
        }
        List<AitherRuntime.Embedding> embeddings = new ArrayList<>(values.size());
        for (JsonNode value : values) {
            embeddings.add(readEmbedding(value));
        }
        return List.copyOf(embeddings);
    }

    public int indexDocuments(List<AitherRuntime.Document> documents) {
        return withOpenClient(() -> indexDocumentsOpen(documents));
    }

    private int indexDocumentsOpen(List<AitherRuntime.Document> documents) {
        Objects.requireNonNull(documents, "documents");
        List<AitherRuntime.Document> request = List.copyOf(documents);
        if (request.size() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "documents must contain at most " + MAX_BATCH_SIZE + " items"
            );
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.indexDocuments(request);
        }

        List<Map<String, Object>> values = new ArrayList<>(request.size());
        for (AitherRuntime.Document document : request) {
            Map<String, Object> value = new LinkedHashMap<>();
            value.put("id", document.id());
            value.put("text", document.text());
            if (document.metadata() != null) {
                value.put("metadata", document.metadata());
            }
            values.add(value);
        }
        JsonNode response = post("/v1/documents/index", Map.of("documents", values));
        JsonNode indexed = response.get("indexed");
        if (indexed == null
            || !indexed.isIntegralNumber()
            || !indexed.canConvertToInt()
            || indexed.intValue() != request.size()) {
            throw new IllegalStateException(
                "Aither service returned an invalid indexed document count"
            );
        }
        return indexed.intValue();
    }

    public List<AitherRuntime.VectorSearchResult> retrieve(String query, int limit) {
        return withOpenClient(() -> retrieveOpen(query, limit));
    }

    private List<AitherRuntime.VectorSearchResult> retrieveOpen(String query, int limit) {
        Objects.requireNonNull(query, "query");
        if (query.isBlank()) {
            throw new IllegalArgumentException("query must not be blank");
        }
        if (limit <= 0 || limit > MAX_RESULTS) {
            throw new IllegalArgumentException(
                "limit must be between 1 and " + MAX_RESULTS
            );
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.retrieve(query, limit);
        }

        JsonNode values = requireArrayField(
            post("/v1/retrieve", Map.of("query", query, "limit", limit)),
            "results"
        );
        List<AitherRuntime.VectorSearchResult> results = new ArrayList<>(values.size());
        for (JsonNode value : values) {
            JsonNode documentNode = requireObjectField(value, "document");
            AitherRuntime.Document document = readDocument(documentNode);
            JsonNode score = value.get("score");
            if (score == null || !score.isNumber() || !Double.isFinite(score.doubleValue())) {
                throw new IllegalStateException(
                    "Aither service returned an invalid VectorStore score"
                );
            }
            results.add(new AitherRuntime.VectorSearchResult(document, score.doubleValue()));
        }
        return List.copyOf(results);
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
            if (embeddedRuntime != null) {
                embeddedRuntime.close();
            }
        } finally {
            writeLock.unlock();
        }
    }

    private JsonNode post(String path, Object payload) {
        byte[] requestBody;
        try {
            requestBody = objectMapper.writeValueAsBytes(payload);
        } catch (JsonProcessingException error) {
            throw new IllegalStateException("Could not encode Aither service request", error);
        }

        HttpRequest request = HttpRequest.newBuilder(serviceUri.resolve(path))
            .timeout(requestTimeout)
            .header("Content-Type", "application/json")
            .header("Accept", "application/json")
            .POST(HttpRequest.BodyPublishers.ofByteArray(requestBody))
            .build();

        HttpResponse<byte[]> response;
        try {
            response = httpClient.send(request, HttpResponse.BodyHandlers.ofByteArray());
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Interrupted while calling the Aither service", error);
        } catch (IOException error) {
            throw new IllegalStateException("Could not call the Aither service", error);
        }

        JsonNode responseBody;
        try {
            responseBody = objectMapper.readTree(response.body());
        } catch (IOException error) {
            if (response.statusCode() < 200 || response.statusCode() >= 300) {
                throw new ServiceException(
                    response.statusCode(),
                    "http_error",
                    "Aither service returned HTTP " + response.statusCode()
                );
            }
            throw new IllegalStateException("Aither service returned invalid JSON", error);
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
            throw new ServiceException(response.statusCode(), code, message);
        }
        if (responseBody == null || !responseBody.isObject()) {
            throw new IllegalStateException("Aither service response must be a JSON object");
        }
        return responseBody;
    }

    private AitherRuntime.Embedding readEmbedding(JsonNode value) {
        JsonNode model = value.get("model");
        JsonNode dimensions = value.get("dimensions");
        JsonNode vectorNode = value.get("vector");
        if (model == null || !model.isTextual() || model.textValue().isBlank()) {
            throw new IllegalStateException("Aither service embedding is missing its model");
        }
        if (dimensions == null
            || !dimensions.isIntegralNumber()
            || !dimensions.canConvertToInt()
            || dimensions.intValue() <= 0) {
            throw new IllegalStateException("Aither service embedding has invalid dimensions");
        }
        if (vectorNode == null || !vectorNode.isArray()
            || vectorNode.size() != dimensions.intValue()) {
            throw new IllegalStateException("Aither service embedding has an invalid vector");
        }

        List<Double> vector = new ArrayList<>(vectorNode.size());
        for (JsonNode component : vectorNode) {
            if (!component.isNumber() || !Double.isFinite(component.doubleValue())) {
                throw new IllegalStateException(
                    "Aither service embedding vector contains a non-finite value"
                );
            }
            vector.add(component.doubleValue());
        }
        return new AitherRuntime.Embedding(model.textValue(), vector);
    }

    private AitherRuntime.Document readDocument(JsonNode value) {
        JsonNode id = value.get("id");
        JsonNode text = value.get("text");
        if (id == null || !id.isTextual() || id.textValue().isBlank()) {
            throw new IllegalStateException("Aither service document is missing its id");
        }
        if (text == null || !text.isTextual() || text.textValue().isBlank()) {
            throw new IllegalStateException("Aither service document is missing its text");
        }
        JsonNode metadataNode = value.get("metadata");
        Map<String, Object> metadata = null;
        if (metadataNode != null && !metadataNode.isNull()) {
            if (!metadataNode.isObject()) {
                throw new IllegalStateException(
                    "Aither service document metadata must be a JSON object"
                );
            }
            metadata = objectMapper.convertValue(metadataNode, OBJECT_MAP);
        }
        return new AitherRuntime.Document(id.textValue(), text.textValue(), metadata);
    }

    private static JsonNode requireObjectField(JsonNode value, String field) {
        JsonNode result = value.get(field);
        if (result == null || !result.isObject()) {
            throw new IllegalStateException(
                "Aither service response is missing object field '" + field + "'"
            );
        }
        return result;
    }

    private static JsonNode requireArrayField(JsonNode value, String field) {
        JsonNode result = value.get(field);
        if (result == null || !result.isArray()) {
            throw new IllegalStateException(
                "Aither service response is missing array field '" + field + "'"
            );
        }
        return result;
    }

    private void ensureOpen() {
        if (closed) {
            throw new IllegalStateException("Aither client has been closed");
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

    private static HttpClient createHttpClient(Duration connectTimeout) {
        return HttpClient.newBuilder()
            .connectTimeout(connectTimeout)
            .version(HttpClient.Version.HTTP_1_1)
            .build();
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

    private static void requireServiceUri(URI uri) {
        if (uri == null) {
            throw new IllegalStateException("Aither service URI is required for this mode");
        }
    }

    public static final class Builder {
        private Mode mode = Mode.AUTO;
        private URI serviceUri;
        private Supplier<AitherRuntime> embeddedRuntimeFactory;
        private Duration connectTimeout = Duration.ofSeconds(2);
        private Duration requestTimeout = Duration.ofSeconds(30);

        private Builder() {}

        public Builder mode(Mode mode) {
            this.mode = Objects.requireNonNull(mode, "mode");
            return this;
        }

        public Builder serviceUri(URI serviceUri) {
            Objects.requireNonNull(serviceUri, "serviceUri");
            if (!"http".equalsIgnoreCase(serviceUri.getScheme())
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
                    "Service URI must be an HTTP endpoint without credentials, query, or fragment"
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
