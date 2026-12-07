package io.aither.sdk.client;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.PersistenceStatus;
import java.io.IOException;
import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;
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
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;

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

    /** HTTP error returned by the standalone service. */
    public static final class ServiceException extends RuntimeException {
        private final int statusCode;
        private final String errorCode;
        private final String requestId;

        private ServiceException(
            int statusCode,
            String errorCode,
            String message,
            String requestId
        ) {
            super(message);
            this.statusCode = statusCode;
            this.errorCode = errorCode;
            this.requestId = requestId;
        }

        public int statusCode() {
            return statusCode;
        }

        public String errorCode() {
            return errorCode;
        }

        /**
         * Returns the service request ID when the response included one.
         *
         * @return response request ID, or {@code null} when the header was absent
         */
        public String requestId() {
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
                throw new IllegalStateException(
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
            throw new IllegalStateException(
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
        return withOpenClient(() -> indexDocumentsOpen(documents));
    }

    private int indexDocumentsOpen(List<Document> documents) {
        Objects.requireNonNull(documents, "documents");
        List<Document> request = List.copyOf(documents);
        if (request.size() > MAX_BATCH_SIZE) {
            throw new IllegalArgumentException(
                "documents must contain at most " + MAX_BATCH_SIZE + " items"
            );
        }
        if (transport == Transport.EMBEDDED) {
            return embeddedRuntime.indexDocuments(request);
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

    public List<VectorSearchResult> retrieve(String query, int limit) {
        return withOpenClient(() -> retrieveOpen(query, limit));
    }

    private List<VectorSearchResult> retrieveOpen(String query, int limit) {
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
        List<VectorSearchResult> results = new ArrayList<>(values.size());
        for (JsonNode value : values) {
            JsonNode documentNode = requireObjectField(value, "document");
            Document document = readDocument(documentNode);
            JsonNode score = value.get("score");
            if (score == null || !score.isNumber() || !Double.isFinite(score.doubleValue())) {
                throw new IllegalStateException(
                    "Aither service returned an invalid VectorStore score"
                );
            }
            results.add(new VectorSearchResult(document, score.doubleValue()));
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
            if (embeddedRuntime != null && ownsEmbeddedRuntime) {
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

    private JsonNode send(HttpRequest request) {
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
                    "Aither service returned HTTP " + response.statusCode(),
                    response.headers().firstValue("X-Request-ID").orElse(null)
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
            throw new ServiceException(
                response.statusCode(),
                code,
                message,
                response.headers().firstValue("X-Request-ID").orElse(null)
            );
        }
        if (responseBody == null || !responseBody.isObject()) {
            throw new IllegalStateException("Aither service response must be a JSON object");
        }
        return responseBody;
    }

    private boolean serviceStatus(String path, String expectedStatus) {
        if (transport != Transport.SERVICE) {
            throw new IllegalStateException(
                "Health checks are only available for the service transport"
            );
        }
        JsonNode response = get(path);
        JsonNode status = response.get("status");
        if (status == null || !status.isTextual()
            || !expectedStatus.equals(status.textValue())) {
            throw new IllegalStateException(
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
                throw new IllegalStateException(
                    "Aither service returned a blank persistence capability"
                );
            }
            JsonNode status = entry.getValue();
            if (!status.isObject()) {
                throw new IllegalStateException(
                    "Aither service returned an invalid persistence status"
                );
            }
            long pending = requireNonNegativeLong(status, "pending");
            long failed = requireNonNegativeLong(status, "failed");
            if (failed > pending) {
                throw new IllegalStateException(
                    "Aither service returned inconsistent persistence counts"
                );
            }
            statuses.put(
                entry.getKey(),
                new PersistenceStatus(
                    pending,
                    failed,
                    optionalPositiveLong(status, "oldest_pending_sequence"),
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
            throw new IllegalStateException(
                "Aither service returned an invalid persistence field '" + field + "'"
            );
        }
        return value.longValue();
    }

    private static Long optionalPositiveLong(JsonNode object, String field) {
        JsonNode value = object.get(field);
        if (value == null || value.isNull()) {
            return null;
        }
        if (!value.isIntegralNumber() || !value.canConvertToLong()
            || value.longValue() <= 0) {
            throw new IllegalStateException(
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
        return new Embedding(model.textValue(), vector);
    }

    private Document readDocument(JsonNode value) {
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
        return new Document(id.textValue(), text.textValue(), metadata);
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
            throw new IllegalStateException(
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
            throw new IllegalStateException("Aither service URI is required for this mode");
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
            if (bearerToken.length() > 1024) {
                throw new IllegalArgumentException("bearerToken must not exceed 1024 characters");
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
