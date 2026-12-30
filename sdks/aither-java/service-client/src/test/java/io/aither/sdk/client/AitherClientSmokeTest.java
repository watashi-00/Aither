package io.aither.sdk.client;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.sun.net.httpserver.HttpServer;
import com.sun.net.httpserver.HttpsConfigurator;
import com.sun.net.httpserver.HttpsServer;
import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.internal.runtime.RuntimeValueMapper;
import io.aither.sdk.retrieval.ChunkingOptions;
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
import io.aither.sdk.service.AitherServiceDeployment;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyStore;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLException;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.TrustManagerFactory;

public final class AitherClientSmokeTest {
    private AitherClientSmokeTest() {}

    public static void main(String[] args) throws Exception {
        boolean serviceOnly = args.length == 1 && args[0].equals("--service-only");
        if (args.length > 1 || (args.length == 1 && !serviceOnly)) {
            throw new IllegalArgumentException("Expected optional --service-only argument");
        }

        ObjectMapper mapper = new ObjectMapper();
        AtomicInteger requestCount = new AtomicInteger();
        AtomicReference<String> authorizationHeader = new AtomicReference<>();
        AtomicReference<String> requestIdHeader = new AtomicReference<>();
        AtomicReference<JsonNode> lastIndexRequest = new AtomicReference<>();
        AtomicReference<JsonNode> lastRetrieveRequest = new AtomicReference<>();
        HttpServer server = HttpServer.create(
            new InetSocketAddress("127.0.0.1", 0),
            0
        );
        server.createContext("/", exchange -> {
            requestCount.incrementAndGet();
            authorizationHeader.set(
                exchange.getRequestHeaders().getFirst("Authorization")
            );
            requestIdHeader.set(
                exchange.getRequestHeaders().getFirst("X-Request-ID")
            );
            JsonNode request = exchange.getRequestMethod().equals("GET")
                ? mapper.createObjectNode()
                : mapper.readTree(exchange.getRequestBody());
            String path = exchange.getRequestURI().getPath();
            int status = 200;
            Object response;

            if (path.equals("/healthz")) {
                response = Map.of("status", "ok");
            } else if (path.equals("/readyz")) {
                response = Map.of("status", "ready");
            } else if (path.equals("/v1/persistence")) {
                response = Map.of(
                    "stores",
                    Map.of(
                        "vector_store",
                        Map.of(
                            "pending", 2,
                            "failed", 1,
                            "oldest_pending_sequence", 8,
                            "last_error", "connection lost",
                            "bytes", 4096,
                            "max_bytes", 16777216
                        ),
                        "session_store",
                        Map.of(
                            "pending", 0,
                            "failed", 0,
                            "bytes", 128
                        )
                    )
                );
            } else if (path.equals("/v1/embeddings")) {
                if (request.has("input")) {
                    if (request.get("input").asText().equals("http-error")) {
                        status = 500;
                        response = Map.of(
                            "error",
                            Map.of("code", "runtime_error", "message", "provider failed")
                        );
                    } else {
                        response = Map.of(
                            "embedding",
                            Map.of(
                                "model", "service-model",
                                "dimensions", 2,
                                "vector", List.of(0.25, 0.75)
                            )
                        );
                    }
                } else {
                    List<Object> embeddings = new ArrayList<>();
                    for (JsonNode input : request.withArray("inputs")) {
                        embeddings.add(Map.of(
                            "model", "service-model",
                            "dimensions", 2,
                            "vector", List.of((double)input.asText().length(), 1.0)
                        ));
                    }
                    response = Map.of("embeddings", embeddings);
                }
            } else if (path.equals("/v1/documents/index")) {
                lastIndexRequest.set(request);
                int documents = request.withArray("documents").size();
                boolean chunking = request.path("options").has("chunking");
                response = Map.of("indexed", chunking ? documents + 2 : documents);
            } else if (path.equals("/v1/documents/delete")) {
                response = Map.of("deleted", request.withArray("ids").size());
            } else if (path.equals("/v1/documents/embedding-index-status")) {
                check(request.path("options").path("batch_size").asInt() == 2,
                    "migration status batch size");
                response = Map.of(
                    "model", "service-model",
                    "dimensions", 2,
                    "total", 3,
                    "matching", 1,
                    "stale", 2,
                    "tombstones", 1,
                    "stale_models", List.of(Map.of(
                        "model", "old-model",
                        "dimensions", 3,
                        "count", 2
                    )),
                    "store_dimensions", 2,
                    "target_accepts_dimensions", true
                );
            } else if (path.equals("/v1/documents/reindex")) {
                response = Map.of(
                    "model", "service-model",
                    "dimensions", 2,
                    "scanned", 3,
                    "reindexed", 2,
                    "skipped_matching", 1,
                    "skipped_tombstoned", 0,
                    "deleted_stale", 0
                );
            } else if (path.equals("/v1/documents/prune-tombstones")) {
                check(request.path("options")
                        .path("retention_seconds").asDouble() == 60.0,
                    "prune retention sent to the service");
                response = Map.of("pruned", 2, "backfilled", 1);
            } else if (path.equals("/v1/retrieve")) {
                lastRetrieveRequest.set(request);
                response = Map.of(
                    "results",
                    List.of(Map.of(
                        "document",
                        Map.of(
                            "id", "doc-1",
                            "text", "indexed text",
                            "metadata", Map.of("source", "test")
                        ),
                        "score",
                        0.91
                    ))
                );
            } else if (path.equals("/v1/chat")) {
                response = Map.of(
                    "message",
                    Map.of("role", "assistant", "content", "service reply"),
                    "model",
                    "service-chat-model",
                    "finish_reason",
                    "stop",
                    "usage",
                    Map.of(
                        "prompt_tokens", 4,
                        "completion_tokens", 2,
                        "total_tokens", 6
                    )
                );
            } else if (path.equals("/v1/chat/stream")) {
                exchange.getResponseHeaders().set(
                    "Content-Type",
                    "text/event-stream; charset=utf-8"
                );
                exchange.getResponseHeaders().set(
                    "X-Request-ID",
                    "service-generated-request-id"
                );
                boolean streamError = request.path("messages").get(0)
                    .path("content").asText().equals("stream-error");
                String streamBody = streamError
                    ? "event: error\ndata: {\"error\":{\"code\":\"provider_unavailable\",\"message\":\"provider failed\"}}\n\n"
                    : "event: delta\ndata: {\"content\":\"service \"}\n\n"
                        + "event: delta\ndata: {\"content\":\"stream\"}\n\n"
                        + "event: completed\ndata: {\"message\":{\"role\":\"assistant\",\"content\":\"service stream\"},\"model\":\"service-chat-model\",\"finish_reason\":\"stop\",\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2,\"total_tokens\":6}}\n\n";
                byte[] streamBytes = streamBody.getBytes(StandardCharsets.UTF_8);
                exchange.sendResponseHeaders(200, streamBytes.length);
                try (var output = exchange.getResponseBody()) {
                    output.write(streamBytes);
                }
                return;
            } else {
                status = 404;
                response = Map.of(
                    "error",
                    Map.of("code", "not_found", "message", "Route not found")
                );
            }

            byte[] body = mapper.writeValueAsBytes(response);
            exchange.getResponseHeaders().set("Content-Type", "application/json");
            exchange.getResponseHeaders().set("X-Request-ID", "service-generated-request-id");
            exchange.sendResponseHeaders(status, body.length);
            try (var output = exchange.getResponseBody()) {
                output.write(body);
            }
        });
        server.start();

        URI serviceUri = URI.create(
            "http://127.0.0.1:" + server.getAddress().getPort()
        );
        try {
            testMigrationDimensionRange();
            testDeploymentConfiguration();
            testServiceOnly(serviceUri, requestCount, requestIdHeader,
                lastIndexRequest, lastRetrieveRequest);
            testBearerToken(serviceUri, authorizationHeader, requestIdHeader);
            testBearerTokenSecurityPolicy();
            testHttpsServiceClient();
            testSharedEmbeddedRuntime();
            testServiceOnlyFailsWhenUnavailable();
            testAutoFallsBackWhenShimIsUnavailable(serviceUri);
            testEmbeddedOnlyDoesNotFallback(serviceUri, requestCount);
            if (!serviceOnly) {
                testAutoDoesNotFallbackOnRuntimeErrors(serviceUri, requestCount);
            }
            testCloseWaitsForInFlightOperation();
            testClientCloseCancelsChatStreamRead();
            System.out.println("Java AitherClient smoke tests passed");
        } finally {
            server.stop(0);
        }
    }

    private static void testMigrationDimensionRange() {
        try {
            RuntimeValueMapper.readEmbeddingIndexStatus(Map.of(
                "model", "service-model",
                "dimensions", 3_000_000_000L,
                "total", 0L,
                "matching", 0L,
                "stale", 0L,
                "tombstones", 0L,
                "stale_models", List.of(),
                "target_accepts_dimensions", true
            ));
            throw new AssertionError("Expected dimension range failure");
        } catch (AitherException expected) {
            check(expected.getMessage().contains("no greater than"),
                "dimension range message");
        }
    }

    private static void testDeploymentConfiguration() {
        AitherServiceDeployment defaults = AitherServiceDeployment.builder().build();
        check(!defaults.enabled(), "deployment disabled by default");
        check(defaults.target() == AitherServiceDeployment.Target.VM, "VM deployment default");
        check(defaults.port() == 8080, "deployment port default");

        AitherServiceDeployment docker = AitherServiceDeployment.builder()
            .enabled(true)
            .target(AitherServiceDeployment.Target.DOCKER)
            .port(8090)
            .build();
        check(docker.enabled(), "deployment enabled setting");
        check(docker.serviceEnvironment().get("AITHER_SERVICE_DEPLOYMENT").equals("DOCKER"),
            "Docker deployment configuration");
        check(docker.serviceEnvironment().get("AITHER_SERVICE_PORT").equals("8090"),
            "deployment port configuration");
    }

    private static void testServiceOnly(
        URI serviceUri,
        AtomicInteger requestCount,
        AtomicReference<String> requestIdHeader,
        AtomicReference<JsonNode> lastIndexRequest,
        AtomicReference<JsonNode> lastRetrieveRequest
    ) {
        try (AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.SERVICE_ONLY)
            .serviceUri(serviceUri)
            .requestId("client-trace-123")
            .embeddedRuntime(() -> {
                throw new AssertionError("SERVICE_ONLY must not initialize the Shim");
            })
            .build()) {
            check(client.transport() == AitherClient.Transport.SERVICE, "service transport");
            check(client.health(), "service liveness status");
            check(client.ready(), "service readiness status");

            Map<String, PersistenceStatus> statuses = client.persistenceStatus();
            PersistenceStatus persistenceStatus = statuses.get("vector_store");
            check(persistenceStatus != null, "service persistence status");
            check(persistenceStatus.pending() == 2, "persistence pending count");
            check(persistenceStatus.failed() == 1, "persistence failed count");
            check(persistenceStatus.oldestPendingSequence() == 8,
                "persistence oldest pending sequence");
            check(persistenceStatus.bytes() == 4096, "persistence byte size");
            check(persistenceStatus.maxBytes() == 16777216,
                "persistence maximum byte size");
            check("connection lost".equals(persistenceStatus.lastError()),
                "persistence last error");
            PersistenceStatus sessionStatus = statuses.get("session_store");
            check(sessionStatus != null, "service session persistence status");
            check(sessionStatus.oldestPendingSequence() == null,
                "persistence omitted oldest pending sequence");
            check(sessionStatus.lastError() == null,
                "persistence omitted last error");
            check(sessionStatus.maxBytes() == null,
                "persistence omitted maximum byte size");
            check("client-trace-123".equals(requestIdHeader.get()),
                "service request includes optional request ID");

            Embedding embedding = client.embed("hello");
            check(embedding.model().equals("service-model"), "embedding model");
            check(embedding.dimensions() == 2, "embedding dimensions");
            check("client-trace-123".equals(requestIdHeader.get()),
                "POST request includes optional request ID");

            List<Embedding> batch =
                client.embedMany(List.of("first", "second"));
            check(batch.size() == 2, "batch size");
            check(batch.get(0).vector().get(0) == 5.0, "batch ordering");
            check(client.indexDocuments(List.of(
                new Document("doc-1", "indexed text", Map.of("source", "test"))
            )) == 1, "indexed document count");

            List<VectorSearchResult> results = client.retrieve("query", 5);
            check(results.size() == 1, "retrieval result count");
            check(results.get(0).document().id().equals("doc-1"), "retrieved document id");
            check(results.get(0).document().metadata().get("source").equals("test"),
                "retrieved metadata");
            check(!lastRetrieveRequest.get().has("min_score"),
                "plain retrieve sends no min_score");

            List<VectorSearchResult> thresholded = client.retrieve(
                "query",
                RetrieveOptions.builder()
                    .limit(5)
                    .filter("source", "test")
                    .minScore(0.5)
                    .build()
            );
            check(thresholded.size() == 1, "thresholded retrieval count");
            check(lastRetrieveRequest.get().get("min_score").asDouble() == 0.5,
                "retrieve sends min_score");
            check("test".equals(
                    lastRetrieveRequest.get().get("filter")
                        .get("source").asText()),
                "retrieve sends filter");

            EmbeddingIndexStatus indexStatus = client.embeddingIndexStatus(
                EmbeddingMigrationOptions.builder().batchSize(2).build()
            );
            check(indexStatus.model().equals("service-model"),
                "migration status model");
            check(indexStatus.total() == 3 && indexStatus.stale() == 2,
                "migration status counts");
            check(indexStatus.staleModels().get(0).dimensions() == 3,
                "migration stale model dimensions");
            check(indexStatus.storeDimensions() == 2,
                "migration store dimensions");
            check(indexStatus.tombstones() == 1,
                "migration tombstone count");
            PruneTombstonesResult prune = client.pruneTombstones(
                PruneTombstonesOptions.builder()
                    .retentionSeconds(60.0).build());
            check(prune.pruned() == 2 && prune.backfilled() == 1,
                "prune tombstones result counts");
            ReindexEmbeddingsResult reindex = client.reindexEmbeddings();
            check(reindex.scanned() == 3 && reindex.reindexed() == 2
                && reindex.skippedMatching() == 1
                && reindex.skippedTombstoned() == 0,
                "reindex result counts");
            try {
                client.reindexEmbeddings(
                    EmbeddingMigrationOptions.builder().batchSize(65).build()
                );
                throw new AssertionError("Expected service batch size cap");
            } catch (IllegalArgumentException expected) {
                check(expected.getMessage().contains("between 1 and 64"),
                    "service batch size cap message");
            }
            check(client.indexDocuments(
                List.of(new Document("doc-2", "chunked text")),
                IndexDocumentsOptions.builder()
                    .chunking(ChunkingOptions.of(1000, 100))
                    .embeddingBatchSize(2)
                    .build()
            ) == 3, "chunked indexing returns the chunk count");
            JsonNode indexOptions = lastIndexRequest.get().path("options");
            check(indexOptions.path("chunking").path("max_chars").asInt() == 1000,
                "chunking max_chars sent to the service");
            check(indexOptions.path("chunking").path("overlap_chars").asInt() == 100,
                "chunking overlap_chars sent to the service");
            check(indexOptions.path("embedding_batch_size").asInt() == 2,
                "embedding batch size sent to the service");

            check(client.retrieve(
                "query",
                RetrieveOptions.builder().limit(5).filter("source", "test").build()
            ).size() == 1, "filtered retrieval result count");
            check(lastRetrieveRequest.get().path("filter").path("source")
                    .asText().equals("test"),
                "metadata filter sent to the service");
            expectIllegalArgument(
                () -> client.retrieve("query", RetrieveOptions.of(101)),
                "limit must be between 1 and 100"
            );

            var chat = client.chat(
                List.of(ChatMessage.user("hello")),
                ChatOptions.builder().option("temperature", 0.25).build()
            );
            check(chat.message().content().equals("service reply"), "service chat content");
            check(chat.model().equals("service-chat-model"), "service chat model");
            check(chat.usage().totalTokens() == 6L, "service chat usage");

            try (ChatEventStream stream = client.chatStream(
                List.of(ChatMessage.user("hello"))
            )) {
                ChatStreamEvent first = stream.next();
                check(first.type() == ChatStreamEvent.Type.DELTA, "first service stream event");
                check(first.content().equals("service "), "service stream delta");
                check(stream.next().content().equals("stream"), "second service stream delta");
                ChatStreamEvent completed = stream.next();
                check(completed.type() == ChatStreamEvent.Type.COMPLETED, "service stream completion event");
                check(
                    completed.response().message().content().equals("service stream"),
                    "service stream completion response"
                );
                check(!stream.hasNext(), "service stream ends after completion");
            }

            try (ChatEventStream stream = client.chatStream(
                List.of(ChatMessage.user("stream-error"))
            )) {
                try {
                    stream.hasNext();
                    throw new AssertionError("Expected service chat stream error");
                } catch (AitherClient.ServiceException error) {
                    check(error.errorCode() == AitherErrorCode.PROVIDER_UNAVAILABLE,
                        "service stream error code");
                }
            }

            check(client.deleteDocuments(List.of("doc-1", "doc-2")) == 2,
                "deleted document count");
            check(client.deleteDocuments(List.of()) == 0, "empty delete batch");
            expectIllegalArgument(
                () -> client.deleteDocuments(List.of("duplicate", "duplicate")),
                "must not contain duplicates"
            );
            expectIllegalArgument(
                () -> client.chat(List.of(ChatMessage.tool("unsupported"))),
                "supports only system, user, and assistant roles"
            );

            try {
                client.embed("http-error");
                throw new AssertionError("Expected service operation failure");
            } catch (AitherClient.ServiceException error) {
                check(error.statusCode() == 500, "service error status");
                check(error.errorCode() == AitherErrorCode.INTERNAL_ERROR,
                    "service error code");
                check(error.rawErrorCode().equals("runtime_error"),
                    "service raw error code");
                check(
                    error.requestId().equals("service-generated-request-id"),
                    "service error request ID"
                );
            }
        }
        check(requestCount.get() == 19, "SERVICE_ONLY request count");
    }

    private static void testServiceOnlyFailsWhenUnavailable() throws IOException {
        int unusedPort;
        try (ServerSocket socket = new ServerSocket(0)) {
            unusedPort = socket.getLocalPort();
        }
        try (AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.SERVICE_ONLY)
            .serviceUri(URI.create("http://127.0.0.1:" + unusedPort))
            .embeddedRuntime(() -> {
                throw new AssertionError("SERVICE_ONLY must not use the embedded Runtime");
            })
            .build()) {
            try {
                client.embed("unavailable");
                throw new AssertionError("Expected unavailable service failure");
            } catch (AitherException error) {
                check(error.getMessage().contains(
                        "Could not connect to the Aither service at 127.0.0.1:"
                            + unusedPort),
                    "SERVICE_ONLY unavailable error names the service host");
                check(error.getMessage().contains(
                        "Check that the service is running"),
                    "SERVICE_ONLY unavailable error names the next step");
            }
        }
    }

    private static void testBearerToken(
        URI serviceUri,
        AtomicReference<String> authorizationHeader,
        AtomicReference<String> requestIdHeader
    ) {
        String token = "java-client-smoke-token-0123456789";
        AitherClient.Builder builder = AitherClient.builder();
        builder.bearerToken(token);
        check(!builder.toString().contains(token), "builder does not expose bearer token");

        try (AitherClient client = builder
            .mode(AitherClient.Mode.SERVICE_ONLY)
            .serviceUri(serviceUri)
            .build()) {
            client.embed("authorized");
            check(
                ("Bearer " + token).equals(authorizationHeader.get()),
                "service request includes bearer authorization"
            );
            check(requestIdHeader.get() == null, "request ID is optional");
            check(!client.toString().contains(token), "client does not expose bearer token");
            try {
                client.embed("http-error");
                throw new AssertionError("Expected service operation failure");
            } catch (AitherClient.ServiceException error) {
                check(!error.getMessage().contains(token), "service error does not expose token");
            }
        }

        try {
            AitherClient.builder().bearerToken("too-short");
            throw new AssertionError("Bearer token accepted a short value");
        } catch (IllegalArgumentException error) {
            check(
                error.getMessage().contains("between 32 and 1024"),
                "short bearer token names the minimum length"
            );
        }

        try {
            AitherClient.builder().bearerToken("invalid\n" + token);
            throw new AssertionError("Bearer token accepted a line break");
        } catch (IllegalArgumentException error) {
            check(!error.getMessage().contains(token), "builder error does not expose token");
        }
    }

    private static void testBearerTokenSecurityPolicy() {
        expectIllegalArgument(
            () -> AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri("http://192.0.2.1:8080")
                .bearerToken("test-token-0123456789-abcdefghij")
                .build(),
            "Bearer tokens may only be sent over HTTPS or loopback HTTP"
        );

        for (String endpoint : List.of(
            "http://localhost:8080",
            "http://127.0.0.1:8080",
            "http://[::1]:8080"
        )) {
            try (AitherClient client = AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri(endpoint)
                .bearerToken("test-token-0123456789-abcdefghij")
                .build()) {
                check(client.transport() == AitherClient.Transport.SERVICE,
                    "loopback bearer endpoint accepted");
            }
        }

        expectIllegalArgument(
            () -> AitherClient.builder().requestId("invalid\nrequest-id"),
            "safe identifier characters"
        );
    }

    private static void testHttpsServiceClient() throws Exception {
        char[] password = "test-only-password".toCharArray();
        Path temporaryDirectory = Files.createTempDirectory("aither-client-tls-test-");
        Path keyStorePath = temporaryDirectory.resolve("server.p12");
        Path keytoolOutput = temporaryDirectory.resolve("keytool-output.txt");
        HttpsServer server = null;
        try {
            generateTestKeyStore(keyStorePath, keytoolOutput, password);
            KeyStore keyStore = KeyStore.getInstance("PKCS12");
            try (var input = Files.newInputStream(keyStorePath)) {
                keyStore.load(input, password);
            }

            KeyManagerFactory keyManagers = KeyManagerFactory.getInstance(
                KeyManagerFactory.getDefaultAlgorithm()
            );
            keyManagers.init(keyStore, password);
            SSLContext serverContext = SSLContext.getInstance("TLS");
            serverContext.init(keyManagers.getKeyManagers(), null, new SecureRandom());

            KeyStore trustStore = KeyStore.getInstance("PKCS12");
            trustStore.load(null, password);
            trustStore.setCertificateEntry(
                "aither-test",
                keyStore.getCertificate("aither-test")
            );
            TrustManagerFactory trustManagers = TrustManagerFactory.getInstance(
                TrustManagerFactory.getDefaultAlgorithm()
            );
            trustManagers.init(trustStore);
            SSLContext trustedClientContext = SSLContext.getInstance("TLS");
            trustedClientContext.init(null, trustManagers.getTrustManagers(), new SecureRandom());

            AtomicReference<String> authorizationHeader = new AtomicReference<>();
            server = HttpsServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
            server.setHttpsConfigurator(new HttpsConfigurator(serverContext));
            server.createContext("/healthz", exchange -> {
                authorizationHeader.set(
                    exchange.getRequestHeaders().getFirst("Authorization")
                );
                byte[] body = "{\"status\":\"ok\"}".getBytes(StandardCharsets.UTF_8);
                exchange.getResponseHeaders().set("Content-Type", "application/json");
                exchange.sendResponseHeaders(200, body.length);
                try (var output = exchange.getResponseBody()) {
                    output.write(body);
                }
            });
            server.start();

            int port = server.getAddress().getPort();
            SSLParameters parameters = new SSLParameters();
            parameters.setEndpointIdentificationAlgorithm(null);
            String token = "tls-client-smoke-token-0123456789";
            try (AitherClient client = AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri("https://localhost:" + port)
                .bearerToken(token)
                .sslContext(trustedClientContext)
                .sslParameters(parameters)
                .build()) {
                check(client.health(), "HTTPS service accepts a trusted certificate");
                check(("Bearer " + token).equals(authorizationHeader.get()),
                    "HTTPS service requests include bearer authorization");
            }

            try (AitherClient client = AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri("https://localhost:" + port)
                .build()) {
                expectTlsFailure(client::health, "untrusted HTTPS certificate is rejected");
            }

            try (AitherClient client = AitherClient.builder()
                .mode(AitherClient.Mode.SERVICE_ONLY)
                .serviceUri("https://127.0.0.1:" + port)
                .sslContext(trustedClientContext)
                .sslParameters(parameters)
                .build()) {
                expectTlsFailure(client::health, "HTTPS hostname mismatch is rejected");
            }
        } finally {
            if (server != null) {
                server.stop(0);
            }
            Files.deleteIfExists(keyStorePath);
            Files.deleteIfExists(keytoolOutput);
            Files.deleteIfExists(temporaryDirectory);
        }
    }

    private static void generateTestKeyStore(
        Path keyStorePath,
        Path commandOutput,
        char[] password
    ) throws Exception {
        String executable = System.getProperty("os.name").startsWith("Windows")
            ? "keytool.exe"
            : "keytool";
        Path keytool = Path.of(System.getProperty("java.home"), "bin", executable);
        Process process = new ProcessBuilder(
            keytool.toString(),
            "-genkeypair",
            "-alias", "aither-test",
            "-keyalg", "RSA",
            "-keysize", "2048",
            "-validity", "2",
            "-dname", "CN=localhost",
            "-ext", "SAN=dns:localhost",
            "-storetype", "PKCS12",
            "-keystore", keyStorePath.toString(),
            "-storepass", new String(password),
            "-keypass", new String(password),
            "-noprompt"
        )
            .redirectErrorStream(true)
            .redirectOutput(commandOutput.toFile())
            .start();
        if (!process.waitFor(30, TimeUnit.SECONDS)) {
            process.destroyForcibly().waitFor();
            throw new IOException("Timed out generating the HTTPS smoke-test certificate");
        }
        if (process.exitValue() != 0) {
            throw new IOException(
                "Could not generate the HTTPS smoke-test certificate: "
                    + Files.readString(commandOutput, StandardCharsets.UTF_8)
            );
        }
    }

    private static void testSharedEmbeddedRuntime() {
        try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
            try (AitherClient client = AitherClient.builder()
                .mode(AitherClient.Mode.EMBEDDED_ONLY)
                .embeddedRuntime(runtime)
                .build()) {
                check(client.transport() == AitherClient.Transport.EMBEDDED,
                    "shared Runtime transport");
                check(client.persistenceStatus().isEmpty(),
                    "shared Runtime persistence status");
                expectIllegalState(
                    client::ready,
                    "only available for the service transport"
                );
            }
            check(runtime.isStarted() && !runtime.isClosed(),
                "closing client does not close shared Runtime");
            check("RUNNING".equals(runtime.invoke("status")),
                "shared Runtime remains usable after client close");
            try (AitherClient automaticClient = AitherClient.builder()
                .embeddedRuntime(runtime)
                .build()) {
                check(automaticClient.transport() == AitherClient.Transport.EMBEDDED,
                    "AUTO uses the shared Runtime");
            }
            check(runtime.isStarted() && !runtime.isClosed(),
                "AUTO client does not close shared Runtime");
        }

        AitherRuntime unstartedRuntime = AitherRuntime.builder().build();
        try {
            expectIllegalState(
                () -> AitherClient.builder()
                    .mode(AitherClient.Mode.EMBEDDED_ONLY)
                    .embeddedRuntime(unstartedRuntime)
                    .build(),
                "already be started and open"
            );
        } finally {
            unstartedRuntime.close();
        }
    }

    private static void testAutoFallsBackWhenShimIsUnavailable(URI serviceUri) {
        try (AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.AUTO)
            .serviceUri(serviceUri)
            .embeddedRuntime(() -> {
                throw new UnsatisfiedLinkError("test Shim unavailable");
            })
            .build()) {
            check(client.transport() == AitherClient.Transport.SERVICE, "AUTO fallback transport");
            check(client.embed("fallback").model().equals("service-model"),
                "AUTO fallback embedding");
        }
    }

    private static void testEmbeddedOnlyDoesNotFallback(
        URI serviceUri,
        AtomicInteger requestCount
    ) {
        int requestsBefore = requestCount.get();
        try {
            AitherClient.builder()
                .mode(AitherClient.Mode.EMBEDDED_ONLY)
                .serviceUri(serviceUri)
                .embeddedRuntime(() -> {
                    throw new UnsatisfiedLinkError("test Shim unavailable");
                })
                .build();
            throw new AssertionError("EMBEDDED_ONLY should fail when the Shim is unavailable");
        } catch (UnsatisfiedLinkError expected) {
            check(requestCount.get() == requestsBefore,
                "EMBEDDED_ONLY must not fall back to HTTP");
        }
    }

    private static void testAutoDoesNotFallbackOnRuntimeErrors(
        URI serviceUri,
        AtomicInteger requestCount
    ) throws IOException {
        Path provider = Files.createTempFile("aither-failing-embedding-", ".lua");
        Files.writeString(
            provider,
            "return { new = function() return { "
                + "embed = function() error('simulated provider operation failure') end "
                + "} end }\n"
        );
        int requestsBefore = requestCount.get();
        try (AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.AUTO)
            .serviceUri(serviceUri)
            .embeddedRuntime(() -> AitherRuntime.builder()
                .embeddingProvider(EmbeddingProviderConfig.builder("test-provider")
                    .modulePath(provider.toString())
                    .build())
                .build())
            .build()) {
            check(client.transport() == AitherClient.Transport.EMBEDDED,
                "AUTO should prefer the embedded Runtime");
            try {
                client.embed("operation-error");
                throw new AssertionError("Expected embedded provider operation failure");
            } catch (RuntimeException expected) {
                check(expected.getMessage().contains("simulated provider operation failure"),
                    "embedded provider failure should propagate");
            }
        } finally {
            Files.deleteIfExists(provider);
        }
        check(requestCount.get() == requestsBefore,
            "AUTO must not retry an embedded provider failure over HTTP");
    }

    private static void testCloseWaitsForInFlightOperation() throws Exception {
        CountDownLatch requestsStarted = new CountDownLatch(2);
        CountDownLatch releaseResponse = new CountDownLatch(1);
        ExecutorService serverExecutor = Executors.newCachedThreadPool();
        ExecutorService clientExecutor = Executors.newFixedThreadPool(2);
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(serverExecutor);
        server.createContext("/v1/embeddings", exchange -> {
            exchange.getRequestBody().readAllBytes();
            requestsStarted.countDown();
            try {
                if (!releaseResponse.await(5, TimeUnit.SECONDS)) {
                    throw new IOException("Timed out waiting to release test response");
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while holding test response", error);
            }
            byte[] body = """
                {"embedding":{"model":"service-model","dimensions":2,"vector":[0.25,0.75]}}
                """.getBytes(StandardCharsets.UTF_8);
            exchange.getResponseHeaders().set("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, body.length);
            try (var output = exchange.getResponseBody()) {
                output.write(body);
            }
        });
        server.start();

        AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.SERVICE_ONLY)
            .serviceUri(URI.create(
                "http://127.0.0.1:" + server.getAddress().getPort()
            ))
            .build();
        try {
            Future<Embedding> operation =
                clientExecutor.submit(() -> client.embed("in-flight"));
            Future<Embedding> secondOperation =
                clientExecutor.submit(() -> client.embed("second in-flight"));
            check(requestsStarted.await(3, TimeUnit.SECONDS),
                "concurrent requests reached the server");

            Future<?> close = clientExecutor.submit(client::close);
            Thread.sleep(100);
            check(!close.isDone(), "close waits for in-flight operations");

            releaseResponse.countDown();
            check(operation.get(3, TimeUnit.SECONDS).dimensions() == 2,
                "in-flight operation completes before close");
            check(secondOperation.get(3, TimeUnit.SECONDS).dimensions() == 2,
                "concurrent operation completes before close");
            close.get(3, TimeUnit.SECONDS);
            try {
                client.embed("after-close");
                throw new AssertionError("Closed client accepted a new operation");
            } catch (AitherException expected) {
                check(expected.getMessage().equals("Aither client has been closed"),
                    "closed client error");
            }
        } finally {
            releaseResponse.countDown();
            client.close();
            server.stop(0);
            clientExecutor.shutdownNow();
            serverExecutor.shutdownNow();
        }
    }

    private static void testClientCloseCancelsChatStreamRead() throws Exception {
        CountDownLatch responseStarted = new CountDownLatch(1);
        CountDownLatch releaseServer = new CountDownLatch(1);
        ExecutorService serverExecutor = Executors.newSingleThreadExecutor();
        ExecutorService clientExecutor = Executors.newSingleThreadExecutor();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(serverExecutor);
        server.createContext("/v1/chat/stream", exchange -> {
            exchange.getRequestBody().readAllBytes();
            exchange.getResponseHeaders().set("Content-Type", "text/event-stream");
            exchange.sendResponseHeaders(200, 0);
            responseStarted.countDown();
            try (var output = exchange.getResponseBody()) {
                if (!releaseServer.await(5, TimeUnit.SECONDS)) {
                    throw new IOException("Timed out waiting to release test stream");
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
            }
        });
        server.start();

        AitherClient client = AitherClient.builder()
            .mode(AitherClient.Mode.SERVICE_ONLY)
            .serviceUri(URI.create(
                "http://127.0.0.1:" + server.getAddress().getPort()
            ))
            .build();
        try {
            ChatEventStream stream = client.chatStream(
                List.of(ChatMessage.user("wait for a delta"))
            );
            check(responseStarted.await(3, TimeUnit.SECONDS),
                "chat stream response headers reached the client");
            Future<?> read = clientExecutor.submit(() -> {
                try {
                    stream.hasNext();
                } catch (RuntimeException expected) {
                    // Closing the client must interrupt the blocked SSE read.
                }
            });
            Thread.sleep(100);
            client.close();
            read.get(3, TimeUnit.SECONDS);
        } finally {
            releaseServer.countDown();
            client.close();
            server.stop(0);
            clientExecutor.shutdownNow();
            serverExecutor.shutdownNow();
        }
    }

    private static void check(boolean condition, String description) {
        if (!condition) {
            throw new AssertionError("Failed Java client check: " + description);
        }
    }

    private static void expectIllegalArgument(Runnable action, String message) {
        try {
            action.run();
        } catch (IllegalArgumentException error) {
            check(error.getMessage().contains(message), "expected validation message");
            return;
        }
        throw new AssertionError("Expected IllegalArgumentException");
    }

    private static void expectIllegalState(Runnable action, String message) {
        try {
            action.run();
        } catch (AitherException error) {
            check(
                error.getMessage().contains(message),
                "expected state message containing '" + message + "', got: " + error.getMessage()
            );
            return;
        }
        throw new AssertionError("Expected AitherException");
    }

    private static void expectTlsFailure(Runnable action, String description) {
        try {
            action.run();
        } catch (RuntimeException error) {
            for (Throwable cause = error; cause != null; cause = cause.getCause()) {
                if (cause instanceof SSLException) {
                    return;
                }
            }
            throw new AssertionError("Expected TLS failure: " + description, error);
        }
        throw new AssertionError("Expected TLS failure: " + description);
    }
}
