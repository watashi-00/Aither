package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.internal.runtime.NativeRuntimeLoader;
import io.aither.sdk.retrieval.ChunkingOptions;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.EmbeddingIndexStatus;
import io.aither.sdk.retrieval.PruneTombstonesOptions;
import io.aither.sdk.retrieval.PruneTombstonesResult;
import io.aither.sdk.retrieval.IndexDocumentsOptions;
import io.aither.sdk.retrieval.ReindexEmbeddingsResult;
import io.aither.sdk.retrieval.RetrieveOptions;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.retrieval.VectorStoreConfig;
import java.io.IOException;
import java.io.InputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

public final class JniBoundarySmokeTest {
    public static void main(String[] args) throws IOException {
        verifyNativeRuntimeDirectoryCleanup();
        verifyReservedOptionGuards();
        verifyInstructionLimitConfiguration();
        verifyToolLimitConfiguration();
        verifyInvokeErrorSurface();

        String input = "Hello, world 🌍";
        AitherRuntime lifecycleRuntime = AitherRuntime.builder().build();
        if (lifecycleRuntime.isStarted() || lifecycleRuntime.isClosed()) {
            throw new AssertionError("New Runtime lifecycle state is incorrect");
        }
        lifecycleRuntime.start();
        if (!lifecycleRuntime.isStarted() || lifecycleRuntime.isClosed()) {
            throw new AssertionError("Started Runtime lifecycle state is incorrect");
        }
        lifecycleRuntime.close();
        if (lifecycleRuntime.isStarted() || !lifecycleRuntime.isClosed()) {
            throw new AssertionError("Closed Runtime lifecycle state is incorrect");
        }

        try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
            try {
                runtime.createAitheron(AitheronConfig.builder()
                    .name("not-enabled")
                    .build());
                throw new AssertionError("Aitheron creation should require explicit opt-in");
            } catch (RuntimeException error) {
                if (error.getMessage() == null
                    || !error.getMessage().contains("Aitheron management is not enabled")) {
                    throw error;
                }
            }
        }

        try (AitherRuntime ignored = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .build()
            .start()) {
        }

        verifyCustomProviderModulePath();
        verifyStaleInterfaceFailsBeforeInitialize();
        verifyPersistenceAndDeleteApis();

        Path extensionRoot = Files.createTempDirectory("aither-test-extension-root-");
        Path firstExtension = extensionRoot.resolve("first");
        Path secondExtension = extensionRoot.resolve("second");
        try {
            createTemporaryExtension(firstExtension, "example.java-first");
            createTemporaryExtension(secondExtension, "example.java-second");

            try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
                Map<String, Object> metadata = runtime.loadExtension(
                    firstExtension.resolve("manifest.lua").toString(),
                    Map.of("prefix", "jni:")
                );
                if (!"example.java-first".equals(metadata.get("name"))
                    || !"STARTED".equals(metadata.get("state"))) {
                    throw new AssertionError(
                        "Lua extension did not load through the typed API"
                    );
                }

                Object extensionResponse =
                    runtime.invokeUndeclaredExtensionOperation(
                        "example.java-first",
                        "echo",
                        ExtensionArguments.builder()
                            .put("message", input)
                            .build()
                    );
                if (!(extensionResponse instanceof Map<?, ?> response)
                    || !("jni:" + input).equals(response.get("message"))
                    || !"RUNNING".equals(response.get("runtime_state"))) {
                    throw new AssertionError(
                        "Undeclared Lua extension call did not cross the JNI boundary"
                    );
                }

                // Extension dispatch cannot bypass the typed API through
                // the generic invoke escape hatch.
                for (String method : List.of(
                    "load_extension",
                    "load_extensions",
                    "invoke_extension",
                    "invoke_declared_extension",
                    "invoke_undeclared_extension",
                    "invoke_extension_capability",
                    "invoke_undeclared_extension_capability"
                )) {
                    try {
                        runtime.invoke(method);
                        throw new AssertionError(
                            "Generic invoke accepted extension dispatch: "
                                + method);
                    } catch (IllegalArgumentException error) {
                        if (!error.getMessage().contains("managed by the SDK")) {
                            throw error;
                        }
                    }
                }
            }

            // Declared functions have no generic Object path: the
            // undeclared escape hatch rejects them by name.
            Path declaredExtension = extensionRoot.resolve("declared");
            createTemporaryDeclaredExtension(declaredExtension);
            try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
                runtime.loadExtension(
                    declaredExtension.resolve("manifest.lua").toString());
                try {
                    runtime.invokeUndeclaredExtensionOperation(
                        "example.java-declared", "config");
                    throw new AssertionError(
                        "Declared function ran through the generic path");
                } catch (IllegalStateException error) {
                    if (!error.getMessage().contains("declared function")
                        || !error.getMessage().contains("extensionInterface")) {
                        throw error;
                    }
                }
                Object pong = runtime.invokeUndeclaredExtensionOperation(
                    "example.java-declared", "ping");
                if (!(pong instanceof Map<?, ?> pongMap)
                    || !Boolean.TRUE.equals(pongMap.get("pong"))) {
                    throw new AssertionError(
                        "Undeclared operation did not run through the escape hatch");
                }
            }

            // Load before start: extensions that register startup hooks,
            // such as observability event callbacks, require this order.
            try (AitherRuntime runtime = AitherRuntime.builder().build()) {
                List<?> extensions = runtime.loadExtensions(
                    ExtensionLoadOptions.builder()
                        .localDirectory(extensionRoot)
                        .enabled("example.java-first", "example.java-second")
                        .configure("example.java-second", "prefix", "jni:")
                        .build()
                );
                if (extensions.size() != 2
                    || !(extensions.get(0) instanceof Map<?, ?> firstMetadata)
                    || !"example.java-first".equals(firstMetadata.get("name"))
                    || !(extensions.get(1) instanceof Map<?, ?> secondMetadata)
                    || !"example.java-second".equals(secondMetadata.get("name"))) {
                    throw new AssertionError(
                        "Multiple Lua extensions were not discovered through the typed API"
                    );
                }

                runtime.start();
                Object extensionResponse = runtime.invokeUndeclaredExtensionOperation(
                    "example.java-second",
                    "echo",
                    ExtensionArguments.builder().put("message", input).build()
                );
                if (!(extensionResponse instanceof Map<?, ?> response)
                    || !("jni:" + input).equals(response.get("message"))) {
                    throw new AssertionError("Discovered Lua extension could not be invoked");
                }
            }

            try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
                List<?> extensions = runtime.loadExtensions(
                    ExtensionLoadOptions.builder()
                        .luaRocksTree(Path.of("tests", "fixtures", "luarocks-tree"))
                        .enable("example.rock-echo")
                        .configure("example.rock-echo", "prefix", "rocks:")
                        .build()
                );
                if (extensions.size() != 1
                    || !(extensions.get(0) instanceof Map<?, ?> metadata)
                    || !"example.rock-echo".equals(metadata.get("name"))
                    || !"STARTED".equals(metadata.get("state"))) {
                    throw new AssertionError(
                        "Java SDK did not load the extension from a LuaRocks tree"
                    );
                }

                Object extensionResponse = runtime.invokeUndeclaredExtensionOperation(
                    "example.rock-echo",
                    "echo",
                    ExtensionArguments.builder().put("message", input).build()
                );
                if (!(extensionResponse instanceof Map<?, ?> response)
                    || !("rocks:" + input).equals(response.get("message"))) {
                    throw new AssertionError(
                        "Java SDK could not invoke the LuaRocks extension"
                    );
                }
            }
        } finally {
            deleteTemporaryExtension(firstExtension);
            deleteTemporaryExtension(secondExtension);
            deleteTemporaryExtension(extensionRoot.resolve("declared"));
            Files.deleteIfExists(extensionRoot);
        }

        try (AitherRuntime runtime = AitherRuntime.builder()
            .enableAitherons()
            .maxResidentAitherons(1)
            .maxAitheronHistoryTurns(2)
            .runtimeBootstrap("sdks/test-fixtures/lua/echo_bootstrap.lua")
            .hostConfiguration(Map.of(
                "model", "host-selected-echo-model",
                "expected_instructions", "You are a test assistant."
            ))
            .build()) {
            assertIllegalState(
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("assistant")
                    .build()),
                "Runtime has not been started"
            );
            runtime.start();
            assertIllegalState(runtime::start, "already been started");

            Map<String, Object> inputValue = Map.of(
                "text", input,
                "enabled", true,
                "score", 12.5,
                "items", List.of("value", List.of())
            );
            Object echoed = runtime.invoke("echo", inputValue);
            if (!(echoed instanceof Map<?, ?> values)
                || !input.equals(values.get("text"))
                || !Boolean.TRUE.equals(values.get("enabled"))
                || !Double.valueOf(12.5).equals(values.get("score"))
                || !(values.get("items") instanceof List<?> items)
                || !items.equals(List.of("value", List.of()))) {
                throw new AssertionError("Generic values did not round-trip through Lua");
            }
            if (runtime.invoke("echo", (Object)null) != null) {
                throw new AssertionError("Null did not round-trip through Lua");
            }

            AitheronConfig aitheronConfig = AitheronConfig.builder()
                .name("assistant")
                .instructions("You are a test assistant.")
                .build();
            Aitheron aitheron = runtime.createAitheron(aitheronConfig);
            assertIllegalState(
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("overflow")
                    .build()),
                "Maximum number of resident Aitherons"
            );

            ChatResponse response = aitheron.chat(
                ChatMessage.user(input)
            );
            if (!("1:" + input).equals(response.message().content())) {
                throw new AssertionError("JNI changed UTF-8 message content");
            }
            if (!"host-selected-echo-model".equals(response.model())) {
                throw new AssertionError("Host configuration did not reach Lua bootstrap");
            }
            if (response.usage() == null
                || response.usage().promptTokens() != 1L
                || response.usage().completionTokens() != 2L
                || response.usage().totalTokens() != 3L) {
                throw new AssertionError("Chat usage was not converted to its Java type");
            }

            ChatResponse continued = aitheron.chat(
                ChatMessage.user("second turn")
            );
            if (!"2:second turn".equals(continued.message().content())) {
                throw new AssertionError("Aitheron did not preserve its in-memory chat history");
            }
            aitheron.clearHistory();
            ChatResponse reset = aitheron.chat(
                ChatMessage.user("after reset")
            );
            if (!"1:after reset".equals(reset.message().content())) {
                throw new AssertionError("Aitheron history was not cleared");
            }
            StringBuilder streamedContent = new StringBuilder();
            ChatResponse streamedResponse = null;
            try (ChatStream stream = aitheron.chatStream(
                ChatMessage.user("streamed turn")
            )) {
                for (ChatStreamEvent event : stream) {
                    if (event.type().equals("delta")) {
                        streamedContent.append(event.content());
                    } else if (event.type().equals("completed")) {
                        streamedResponse = event.response();
                    } else {
                        throw new AssertionError("Unexpected chat stream event");
                    }
                }
            }
            if (!"2:streamed turn".contentEquals(streamedContent)
                || streamedResponse == null
                || !"2:streamed turn".equals(streamedResponse.message().content())
                || !"stop".equals(streamedResponse.finishReason())
                || streamedResponse.usage() == null) {
                throw new AssertionError("Aitheron chat stream did not deliver chunks and completion");
            }
            ChatResponse afterStream = aitheron.chat(
                ChatMessage.user("after stream")
            );
            if (!"3:after stream".equals(afterStream.message().content())) {
                throw new AssertionError("Aitheron history did not include the streamed response");
            }
            ChatResponse boundedHistory = aitheron.chat(
                ChatMessage.user("after history limit")
            );
            if (!"3:after history limit".equals(boundedHistory.message().content())) {
                throw new AssertionError(
                    "Aitheron history limit returned " + boundedHistory.message().content()
                );
            }
            StringBuilder directStreamContent = new StringBuilder();
            try (ChatEventStream stream = runtime.chatStream(List.of(
                ChatMessage.system("You are a test assistant."),
                ChatMessage.user("direct stream")
            ))) {
                for (ChatStreamEvent event : stream) {
                    if (event.type().equals("delta")) {
                        directStreamContent.append(event.content());
                    }
                }
            }
            if (!"1:direct stream".contentEquals(directStreamContent)) {
                throw new AssertionError("Runtime chat stream did not deliver content deltas");
            }
            aitheron.close();
            aitheron.close();
            assertIllegalState(
                () -> aitheron.chat(ChatMessage.user("closed")),
                "Aitheron has been closed"
            );
            try (Aitheron replacement = runtime.createAitheron(
                AitheronConfig.builder()
                    .name(aitheronConfig.name())
                    .instructions(aitheronConfig.instructions())
                    .build()
            )) {
                if (!"assistant".equals(replacement.name())) {
                    throw new AssertionError("Replacement Aitheron configuration was not retained");
                }
            }

            Embedding embedding = runtime.embed(input);
            if (!"host-selected-echo-model".equals(embedding.model())
                || embedding.dimensions() != 2
                || embedding.vector().get(0) != input.getBytes(StandardCharsets.UTF_8).length
                || embedding.vector().get(1) != 0.5) {
                throw new AssertionError("Embedding response was not converted to its Java type");
            }
            List<Embedding> embeddingBatch = runtime.embedMany(
                List.of("first", "second")
            );
            if (embeddingBatch.size() != 2
                || embeddingBatch.get(0).vector().get(0) != "first".length()
                || embeddingBatch.get(1).vector().get(0) != "second".length()
                || !embeddingBatch.get(0).model().equals(embedding.model())) {
                throw new AssertionError("Embedding batch fallback lost input order");
            }
            if (!runtime.embedMany(List.of()).isEmpty()) {
                throw new AssertionError("Empty embedding batch should return an empty list");
            }
        }

        verifyBlockedChatStreamCancellation();
        verifyChatStreamTotalDeadline();
        verifyAsyncChatConcurrency();
        verifyAsyncChatCancellation();
        verifySyncChatInterruptedByRuntimeClose();
        verifySyncEmbeddingInterruptedByRuntimeClose();
        verifyAsyncChatWithHostToolsCancellation();
        verifyNativeLifecycleStress();

        System.out.println(
            "Java/JNI lifecycle, chat, embeddings, retrieval, persistence, "
                + "and UTF-8 smoke tests passed."
        );
    }

    private static void verifyInstructionLimitConfiguration() {
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxInstructionsPerCall(0),
            "positive safe integer"
        );
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxInstructionsPerCall(Long.MAX_VALUE),
            "positive safe integer"
        );
        try (AitherRuntime ignored = AitherRuntime.builder()
            .maxInstructionsPerCall(100_000_000L)
            .build()
            .start()) {
        }
    }

    private static void verifyToolLimitConfiguration() {
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxToolSteps(0),
            "between 1 and 65536"
        );
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxToolSteps(65_537),
            "between 1 and 65536"
        );
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxToolResultBytes(0),
            "between 1 and 16777216"
        );
        assertIllegalArgument(
            () -> AitherRuntime.builder().maxToolResultBytes(16_777_217),
            "between 1 and 16777216"
        );
        try (AitherRuntime ignored = AitherRuntime.builder()
            .maxToolSteps(65_536)
            .maxToolResultBytes(16_777_216)
            .build()
            .start()) {
        }
    }

    private static void verifyInvokeErrorSurface() {
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("fake")
                .model("fake-model")
                .option("script", List.of(Map.of("content", "ok")))
                .build())
            .enableAitherons()
            .build()
            .start()) {
            // The Shim already prefixes Lua errors with the internal
            // method name. The Java surface must name it once, in the
            // same shape the JavaScript SDK exposes.
            assertInvokeError(
                () -> runtime.createAitheron(AitheronConfig.builder()
                    .name("memory-without-store")
                    .sessionId("memory-without-store")
                    .memory(AitheronMemoryConfig.builder().build())
                    .build()),
                "Aither invoke failed: create_aitheron: "
                    + "Aitheron memory requires a configured vector_store"
            );
            Aitheron plain = runtime.createAitheron(AitheronConfig.builder()
                .name("plain")
                .build());
            assertInvokeError(
                () -> plain.remember("a fact"),
                "Aither invoke failed: aitheron_remember: "
                    + "Aitheron long-term memory is not enabled for this Aitheron"
            );
        }
    }

    private static void assertInvokeError(Runnable operation, String expectedMessage) {
        try {
            operation.run();
        } catch (IllegalStateException error) {
            if (expectedMessage.equals(error.getMessage())) {
                return;
            }
            throw new AssertionError(
                "Unexpected invoke error message: " + error.getMessage(), error);
        }
        throw new AssertionError("Expected IllegalStateException: " + expectedMessage);
    }

    private static void verifyCustomProviderModulePath() throws IOException {
        String modulePath = Path.of(
            "tests",
            "fixtures",
            "lua",
            "custom_chat_provider.lua"
        ).toAbsolutePath().toString();
        String vectorStorePath = Path.of(
            "tests",
            "fixtures",
            "lua",
            "memory_vector_store.lua"
        ).toAbsolutePath().toString();

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("custom-java-chat")
                .build())
            .embeddingProvider(EmbeddingProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("custom-java-embedding")
                .build())
            .vectorStore(VectorStoreConfig.builder("custom")
                .modulePath(vectorStorePath)
                .build())
            .build()
            .start()) {
            ChatResponse response = runtime.chat(
                List.of(ChatMessage.user("hello from Java")),
                ChatOptions.builder()
                    .option("temperature", 0.2)
                    .build()
            );
            if (!"custom-java-chat".equals(response.model())
                || !"custom:hello from Java".equals(response.message().content())) {
                throw new AssertionError("Custom chat provider module was not loaded");
            }

            Embedding embedding = runtime.embed("custom");
            if (!"custom-java-embedding".equals(embedding.model())
                || embedding.dimensions() != 1
                || embedding.vector().get(0) != 6) {
                throw new AssertionError("Custom embedding provider module was not loaded");
            }

            List<Document> documents = List.of(
                Document.builder()
                    .id("first")
                    .text("first")
                    .metadata("source", "one")
                    .build(),
                Document.builder()
                    .id("second")
                    .text("second")
                    .metadata("source", "two")
                    .build()
            );
            if (runtime.indexDocuments(documents) != 2) {
                throw new AssertionError("Java retrieval did not report the indexed count");
            }
            List<VectorSearchResult> results = runtime.retrieve("query", 1);
            if (results.size() != 1
                || !"second".equals(results.get(0).document().id())
                || !"two".equals(results.get(0).document().metadata().get("source"))
                || results.get(0).score() != 30) {
                throw new AssertionError(
                    "Java retrieval did not preserve the store ranking and metadata"
                );
            }

            IndexDocumentsOptions chunking = IndexDocumentsOptions.builder()
                .chunking(ChunkingOptions.of(12))
                .embeddingBatchSize(1)
                .build();
            Document chunked = Document.builder()
                .id("chunked")
                .text("alpha beta gamma delta epsilon zeta")
                .metadata("tenant", "acme")
                .build();
            if (runtime.indexDocuments(List.of(chunked), chunking) != 3) {
                throw new AssertionError(
                    "Java chunked indexing did not return the chunk count"
                );
            }
            List<VectorSearchResult> chunks = runtime.retrieve(
                "query",
                RetrieveOptions.builder()
                    .limit(10)
                    .filter("tenant", "acme")
                    .build()
            );
            if (chunks.size() != 3
                || chunks.stream().anyMatch(result ->
                    !"chunked".equals(
                        result.document().metadata().get("aither_source_id"))
                    || !(result.document().metadata()
                        .get("aither_chunk_count") instanceof Number count)
                    || count.intValue() != 3
                    || !result.document().id().startsWith("chunked#chunk-"))) {
                throw new AssertionError(
                    "Java metadata filter did not return only the chunks: "
                        + chunks
                );
            }
            List<VectorSearchResult> filtered = runtime.retrieve(
                "query",
                RetrieveOptions.of(10, Map.of("source", "one"))
            );
            if (filtered.size() != 1
                || !"first".equals(filtered.get(0).document().id())) {
                throw new AssertionError(
                    "Java metadata filter did not restrict retrieval"
                );
            }
            if (!runtime.retrieve(
                "query",
                RetrieveOptions.of(10, Map.of("tenant", "other"))
            ).isEmpty()) {
                throw new AssertionError(
                    "Java metadata filter matched a different tenant"
                );
            }
            Document shortened = Document.builder()
                .id("chunked")
                .text("alpha beta")
                .metadata("tenant", "acme")
                .build();
            if (runtime.indexDocuments(List.of(shortened), chunking) != 1
                || runtime.retrieve(
                    "query",
                    RetrieveOptions.of(10, Map.of("tenant", "acme"))
                ).size() != 1) {
                throw new AssertionError(
                    "Java chunked reindex did not remove stale chunks"
                );
            }
            assertIllegalArgument(
                () -> runtime.chat(
                    List.of(ChatMessage.user("reserved option")),
                    ChatOptions.builder().option("_aither_transport", "unsafe").build()
                ),
                "reserved for the Aither Runtime"
            );
            assertIllegalArgument(
                () -> runtime.chatStream(
                    List.of(ChatMessage.user("reserved option")),
                    ChatOptions.builder().option("_aither_cancel_token", 1).build()
                ),
                "reserved for the Aither Runtime"
            );
            assertIllegalArgument(
                () -> runtime.invoke(
                    "chat",
                    List.of(Map.of("role", "user", "content", "reserved option")),
                    Map.of("_aither_transport", "unsafe")
                ),
                "reserved for the Aither Runtime"
            );
            assertIllegalArgument(
                () -> runtime.invoke(
                    "retrieve",
                    "reserved option",
                    Map.of("_aither_transport", "unsafe")
                ),
                "reserved for the Aither Runtime"
            );
            assertIllegalArgument(
                () -> runtime.invoke(
                    "open_aitheron_chat_stream",
                    1L,
                    Map.of("role", "user", "content", "reserved option"),
                    ChatOptions.builder().option("_aither_cancel_token", 1).build()
                ),
                "reserved for the Aither Runtime"
            );
        }
    }

    private static void verifyReservedOptionGuards() {
        assertIllegalArgument(
            () -> ChatOptions.builder().option("_aither_cancel_token", 1),
            "reserved for the Aither Runtime"
        );
        assertIllegalArgument(
            () -> ChatProviderConfig.builder("custom")
                .option("_aither_transport", "unsafe"),
            "reserved for the Aither Runtime"
        );
        assertIllegalArgument(
            () -> SessionStoreConfig.builder("memory")
                .option("_aither_transport", "unsafe"),
            "reserved for the Aither Runtime"
        );
        assertIllegalArgument(
            () -> AitheronConfig.builder().name("assistant").instructions("").sessionId("  ").build(),
            "sessionId must not be blank"
        );
    }

    private static void verifyPersistenceAndDeleteApis() throws IOException {
        String chatProviderPath = Path.of(
            "tests",
            "fixtures",
            "lua",
            "custom_chat_provider.lua"
        ).toAbsolutePath().toString();
        String vectorStorePath = Path.of(
            "tests",
            "fixtures",
            "lua",
            "memory_vector_store.lua"
        ).toAbsolutePath().toString();
        Path outboxDirectory = Files.createTempDirectory("aither-java-session-outbox-");
        Path outboxFile = outboxDirectory.resolve("session-outbox.json");

        try {
            SessionStoreConfig sessionStore = SessionStoreConfig.builder("memory")
                .option("write_policy", "outbox")
                .option("outbox", Map.of("path", outboxFile.toString()))
                .build();
            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("custom")
                    .modulePath(chatProviderPath)
                    .model("persistence-test")
                    .build())
                .embeddingProvider(EmbeddingProviderConfig.builder("custom")
                    .modulePath(chatProviderPath)
                    .model("persistence-test")
                    .build())
                .vectorStore(VectorStoreConfig.builder("custom")
                    .modulePath(vectorStorePath)
                    .build())
                .sessionStore(sessionStore)
                .enableAitherons()
                .build()
                .start()) {
                Map<String, PersistenceStatus> statuses = runtime.persistenceStatus();
                PersistenceStatus status = statuses.get("session_store");
                if (status == null
                    || status.pending() != 0
                    || status.failed() != 0
                    || status.oldestPendingSequence() != null
                    || status.lastError() != null
                    || status.bytes() < 0
                    || status.maxBytes() == null
                    || status.maxBytes() <= 0) {
                    throw new AssertionError("Persistence status was not mapped correctly");
                }

                Map<String, PersistenceRetryResult> retryResults =
                    runtime.retryPersistence(true);
                PersistenceRetryResult retryResult = retryResults.get("session_store");
                if (retryResult == null
                    || retryResult.attempted() != 0
                    || retryResult.delivered() != 0
                    || retryResult.remaining() != 0
                    || retryResult.lastError() != null) {
                    throw new AssertionError("Persistence retry results were not mapped");
                }

                if (runtime.indexDocuments(List.of(new Document("delete-me", "content"))) != 1
                    || runtime.deleteDocuments(List.of("delete-me")) != 1
                    || runtime.deleteDocuments(List.of("missing")) != 0
                    || runtime.deleteDocuments(List.of()) != 0) {
                    throw new AssertionError("Typed document deletion returned a wrong count");
                }

                if (runtime.indexDocuments(List.of(new Document("keep-me", "content"))) != 1) {
                    throw new AssertionError("Indexing for embedding status failed");
                }
                EmbeddingIndexStatus embeddingStatus =
                    runtime.embeddingIndexStatus();
                if (embeddingStatus.total() != 1
                    || embeddingStatus.matching() != 1
                    || embeddingStatus.stale() != 0
                    || embeddingStatus.tombstones() != 2
                    || !embeddingStatus.staleModels().isEmpty()
                    || embeddingStatus.storeDimensions() != null
                    || !embeddingStatus.targetAcceptsDimensions()) {
                    throw new AssertionError(
                        "Embedding index status was not mapped correctly: "
                            + embeddingStatus
                    );
                }
                ReindexEmbeddingsResult reindex =
                    runtime.reindexEmbeddings();
                if (reindex.scanned() != 1
                    || reindex.reindexed() != 0
                    || reindex.skippedMatching() != 1
                    || reindex.skippedTombstoned() != 0
                    || reindex.deletedStale() != 0) {
                    throw new AssertionError(
                        "Reindex result was not mapped correctly: " + reindex
                    );
                }

                PruneTombstonesResult prune = runtime.pruneTombstones(
                    PruneTombstonesOptions.builder()
                        .retentionSeconds(0.0).build());
                if (prune.pruned() != 2 || prune.backfilled() != 0
                    || runtime.embeddingIndexStatus().tombstones() != 0) {
                    throw new AssertionError(
                        "Prune tombstones result was not mapped correctly: "
                            + prune
                    );
                }

                assertIllegalArgument(
                    () -> runtime.createAitheron(
                        AitheronConfig.builder().name("missing-session-id").build()
                    ),
                    "sessionId"
                );
                Aitheron aitheron = runtime.createAitheron(
                    AitheronConfig.builder()
                        .name("session-backed")
                        .sessionId("java-session")
                        .build()
                );
                aitheron.chat(ChatMessage.user("persist this turn"));
                assertIllegalState(
                    () -> runtime.deleteAitheronSession("java-session"),
                    "Cannot delete an active Aitheron session"
                );
                aitheron.close();
                runtime.deleteAitheronSession("java-session");
                try (Aitheron replacement = runtime.createAitheron(
                    AitheronConfig.builder()
                        .name("session-backed")
                        .sessionId("java-session")
                        .build()
                )) {
                    if (!"session-backed".equals(replacement.name())) {
                        throw new AssertionError("Aitheron session could not be recreated");
                    }
                }
            }
        } finally {
            try (var files = Files.list(outboxDirectory)) {
                for (Path file : files.toList()) {
                    Files.deleteIfExists(file);
                }
            }
            Files.deleteIfExists(outboxDirectory);
        }
    }

    private static void verifyAsyncChatConcurrency() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch requestsReceived = new CountDownLatch(2);
            CountDownLatch releaseResponses = new CountDownLatch(1);
            ExecutorService executor = Executors.newSingleThreadExecutor();
            Future<?> serverTask = executor.submit(() -> {
                try (Socket first = server.accept(); Socket second = server.accept()) {
                    readHttpRequestHeaders(first.getInputStream());
                    requestsReceived.countDown();
                    readHttpRequestHeaders(second.getInputStream());
                    requestsReceived.countDown();
                    if (!releaseResponses.await(3, TimeUnit.SECONDS)) {
                        throw new IOException("Timed out waiting to release fake responses");
                    }
                    writeFakeOllamaResponse(first);
                    writeFakeOllamaResponse(second);
                } catch (IOException error) {
                    throw new RuntimeException(error);
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new RuntimeException(error);
                }
            });

            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "async-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .enableAitherons()
                .maxResidentAitherons(2)
                .concurrency(2, 0, 2)
                .build()
                .start()) {
                Aitheron firstAitheron = runtime.createAitheron(
                    AitheronConfig.builder().name("first").build()
                );
                Aitheron secondAitheron = runtime.createAitheron(
                    AitheronConfig.builder().name("second").build()
                );
                CompletableFuture<ChatResponse> first = firstAitheron.chatAsync(
                    ChatMessage.user("first request"),
                    ChatOptions.builder().option("temperature", 0.2).build()
                );
                CompletableFuture<ChatResponse> second = secondAitheron.chatAsync(
                    ChatMessage.user("second request")
                );
                if (!requestsReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Async Aitheron requests did not overlap at the fake provider"
                    );
                }
                releaseResponses.countDown();
                ChatResponse firstResponse = first.get(5, TimeUnit.SECONDS);
                ChatResponse secondResponse = second.get(5, TimeUnit.SECONDS);
                if (!"async response".equals(firstResponse.message().content())
                    || !"async response".equals(secondResponse.message().content())) {
                    throw new AssertionError("Async Aitheron chat returned an unexpected response");
                }
                firstAitheron.close();
                secondAitheron.close();
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while testing asynchronous chat", error);
            } catch (ExecutionException | TimeoutException error) {
                throw new IOException("Asynchronous chat did not complete", error);
            } finally {
                releaseResponses.countDown();
                server.close();
                executor.shutdownNow();
            }
            awaitServerTask(serverTask, "Fake async chat provider did not stop");
        }
    }

    private static void verifyAsyncChatCancellation() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch requestReceived = new CountDownLatch(1);
            CountDownLatch connectionClosed = new CountDownLatch(1);
            ExecutorService executor = Executors.newSingleThreadExecutor();
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    readHttpRequestHeaders(client.getInputStream());
                    requestReceived.countDown();
                    while (client.getInputStream().read() >= 0) {
                    }
                } catch (IOException expectedAfterCancellation) {
                    // Closing the native worker socket is the expected cancellation signal.
                } finally {
                    connectionClosed.countDown();
                }
            });

            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "async-cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .enableAitherons()
                .timeoutSeconds(10)
                .concurrency(1, 0, 1)
                .build()
                .start()) {
                Aitheron agent = runtime.createAitheron(
                    AitheronConfig.builder().name("cancellation").build()
                );
                CompletableFuture<ChatResponse> response = agent.chatAsync(
                    ChatMessage.user("cancel this request")
                );
                if (!requestReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError("Async request did not reach the fake provider");
                }
                if (!response.cancel(true)) {
                    throw new AssertionError("Async chat future did not accept cancellation");
                }
                if (!connectionClosed.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Cancelling the future did not close the native worker connection"
                    );
                }
                agent.close();
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while testing async cancellation", error);
            } finally {
                server.close();
                executor.shutdownNow();
            }
            awaitServerTask(serverTask, "Fake cancellation provider did not stop");
        }
    }

    private static void verifySyncChatInterruptedByRuntimeClose() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch requestReceived = new CountDownLatch(1);
            CountDownLatch connectionClosed = new CountDownLatch(1);
            ExecutorService executor = Executors.newFixedThreadPool(2);
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    readHttpRequestHeaders(client.getInputStream());
                    requestReceived.countDown();
                    while (client.getInputStream().read() >= 0) {
                    }
                } catch (IOException expectedAfterCancellation) {
                    // Closing the provider socket is the expected cancellation signal.
                } finally {
                    connectionClosed.countDown();
                }
            });

            AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "sync-close-cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .timeoutSeconds(10)
                .build()
                .start();
            try {
                Future<?> chatTask = executor.submit(() -> {
                    runtime.chat(List.of(ChatMessage.user("wait for the provider")));
                    return null;
                });
                if (!requestReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError("Sync request did not reach the fake provider");
                }
                long closeStarted = System.nanoTime();
                runtime.close();
                long closeMillis = TimeUnit.NANOSECONDS.toMillis(
                    System.nanoTime() - closeStarted
                );
                if (closeMillis > 3000) {
                    throw new AssertionError(
                        "Runtime.close waited for the in-flight provider call: "
                            + closeMillis + " ms"
                    );
                }
                try {
                    chatTask.get(3, TimeUnit.SECONDS);
                    throw new AssertionError(
                        "Interrupted sync chat unexpectedly succeeded"
                    );
                } catch (ExecutionException expected) {
                    // The cancelled provider call surfaces as a Runtime failure.
                } catch (TimeoutException error) {
                    throw new AssertionError(
                        "Sync chat did not return after Runtime.close", error
                    );
                }
                if (!connectionClosed.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Runtime.close did not close the provider connection"
                    );
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException(
                    "Interrupted while testing sync chat cancellation", error
                );
            } finally {
                runtime.close();
                server.close();
                executor.shutdownNow();
            }
            awaitServerTask(serverTask, "Fake sync cancellation provider did not stop");
        }
    }

    private static void verifySyncEmbeddingInterruptedByRuntimeClose()
        throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch requestReceived = new CountDownLatch(1);
            CountDownLatch connectionClosed = new CountDownLatch(1);
            ExecutorService executor = Executors.newFixedThreadPool(2);
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    readHttpRequestHeaders(client.getInputStream());
                    requestReceived.countDown();
                    while (client.getInputStream().read() >= 0) {
                    }
                } catch (IOException expectedAfterCancellation) {
                    // Closing the provider socket is the expected cancellation signal.
                } finally {
                    connectionClosed.countDown();
                }
            });

            AitherRuntime runtime = AitherRuntime.builder()
                .embeddingProvider(EmbeddingProviderConfig.builder("ollama")
                    .options(Map.of(
                        "model", "sync-close-cancellation-test",
                        "base_url", "http://127.0.0.1:" + server.getLocalPort()
                    )).build())
                .timeoutSeconds(10)
                .build()
                .start();
            try {
                Future<?> embedTask = executor.submit(() -> {
                    runtime.embed("wait for the provider");
                    return null;
                });
                if (!requestReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Sync embedding request did not reach the fake provider");
                }
                long closeStarted = System.nanoTime();
                runtime.close();
                long closeMillis = TimeUnit.NANOSECONDS.toMillis(
                    System.nanoTime() - closeStarted
                );
                if (closeMillis > 3000) {
                    throw new AssertionError(
                        "Runtime.close waited for the in-flight embedding call: "
                            + closeMillis + " ms"
                    );
                }
                try {
                    embedTask.get(3, TimeUnit.SECONDS);
                    throw new AssertionError(
                        "Interrupted sync embedding unexpectedly succeeded"
                    );
                } catch (ExecutionException expected) {
                    // The cancelled provider call surfaces as a Runtime failure.
                } catch (TimeoutException error) {
                    throw new AssertionError(
                        "Sync embedding did not return after Runtime.close", error
                    );
                }
                if (!connectionClosed.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Runtime.close did not close the provider connection"
                    );
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException(
                    "Interrupted while testing sync embedding cancellation", error
                );
            } finally {
                runtime.close();
                server.close();
                executor.shutdownNow();
            }
            awaitServerTask(
                serverTask, "Fake sync embedding provider did not stop");
        }
    }

    private static void verifyAsyncChatWithHostToolsCancellation() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch requestReceived = new CountDownLatch(1);
            CountDownLatch connectionClosed = new CountDownLatch(1);
            ExecutorService executor = Executors.newSingleThreadExecutor();
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    readHttpRequestHeaders(client.getInputStream());
                    requestReceived.countDown();
                    while (client.getInputStream().read() >= 0) {
                    }
                } catch (IOException expectedAfterCancellation) {
                    // Closing the provider socket is the expected cancellation signal.
                } finally {
                    connectionClosed.countDown();
                }
            });

            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "async-host-tools-cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .tool(AitherTool.builder("lookup_value")
                    .description("Look up a value")
                    .inputSchema(Map.of(
                        "type", "object",
                        "properties", Map.of(),
                        "required", List.of()
                    ))
                    .handler(arguments -> Map.of("value", "found"))
                    .build())
                .enableAitherons()
                .timeoutSeconds(10)
                .concurrency(1, 0, 1)
                .build()
                .start()) {
                Aitheron agent = runtime.createAitheron(
                    AitheronConfig.builder().name("host-tools-cancellation").build()
                );
                CompletableFuture<ChatResponse> response = agent.chatAsync(
                    ChatMessage.user("cancel this request")
                );
                if (!requestReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Async host-tools request did not reach the fake provider"
                    );
                }
                if (!response.cancel(true)) {
                    throw new AssertionError(
                        "Async host-tools chat future did not accept cancellation"
                    );
                }
                if (!connectionClosed.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Cancelling the host-tools future did not close "
                            + "the provider connection"
                    );
                }
                agent.close();
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException(
                    "Interrupted while testing async host-tools cancellation", error
                );
            } finally {
                server.close();
                executor.shutdownNow();
            }
            awaitServerTask(
                serverTask, "Fake host-tools cancellation provider did not stop"
            );
        }
    }

    private static void writeFakeOllamaResponse(Socket client) throws IOException {
        var output = client.getOutputStream();
        output.write(
            ("HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/x-ndjson\r\n"
                + "Transfer-Encoding: chunked\r\n"
                + "Connection: close\r\n\r\n")
                .getBytes(StandardCharsets.US_ASCII)
        );
        String[] rows = {
            "{\"model\":\"async-test\",\"message\":{\"role\":\"assistant\","
                + "\"content\":\"async response\"},\"done\":false}",
            "{\"model\":\"async-test\",\"message\":{\"role\":\"assistant\","
                + "\"content\":\"\"},\"done\":true,\"done_reason\":\"stop\","
                + "\"prompt_eval_count\":1,\"eval_count\":2}"
        };
        for (String row : rows) {
            byte[] chunk = (row + "\n").getBytes(StandardCharsets.UTF_8);
            output.write(
                (Integer.toHexString(chunk.length) + "\r\n")
                    .getBytes(StandardCharsets.US_ASCII)
            );
            output.write(chunk);
            output.write("\r\n".getBytes(StandardCharsets.US_ASCII));
            output.flush();
        }
        output.write("0\r\n\r\n".getBytes(StandardCharsets.US_ASCII));
        output.flush();
    }

    private static void awaitServerTask(Future<?> serverTask, String message)
        throws IOException {
        try {
            serverTask.get(3, TimeUnit.SECONDS);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new IOException(message, error);
        } catch (ExecutionException | TimeoutException error) {
            throw new IOException(message, error);
        }
    }

    private static void verifyBlockedChatStreamCancellation() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            CountDownLatch responseHeadersSent = new CountDownLatch(1);
            ExecutorService executor = Executors.newFixedThreadPool(2);
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    InputStream request = client.getInputStream();
                    readHttpRequestHeaders(request);

                    client.getOutputStream().write(
                        ("HTTP/1.1 200 OK\r\n"
                            + "Transfer-Encoding: chunked\r\n"
                            + "Connection: keep-alive\r\n\r\n")
                            .getBytes(StandardCharsets.US_ASCII)
                    );
                    client.getOutputStream().flush();
                    responseHeadersSent.countDown();
                    try {
                        while (request.read() >= 0) {
                        }
                    } catch (IOException ignored) {
                    }
                } catch (IOException error) {
                    throw new RuntimeException(error);
                }
            });

            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .enableAitherons()
                .timeoutSeconds(10)
                .totalTimeoutSeconds(20)
                .build()
                .start()) {
                Aitheron agent = runtime.createAitheron(
                    AitheronConfig.builder()
                        .name("cancellation-test")
                        .build()
                );
                try (ChatStream stream = agent.chatStream(
                    ChatMessage.user("Wait for a response.")
                )) {
                    if (!responseHeadersSent.await(2, TimeUnit.SECONDS)) {
                        throw new AssertionError("Fake server did not send stream headers");
                    }
                    Future<Boolean> pendingRead = executor.submit(stream::hasNext);
                    Thread.sleep(100);
                    if (pendingRead.isDone()) {
                        throw new AssertionError("The fake server did not block the stream read");
                    }
                    long closeStarted = System.nanoTime();
                    stream.close();
                    long closeMillis = TimeUnit.NANOSECONDS.toMillis(
                        System.nanoTime() - closeStarted
                    );
                    if (closeMillis > 2000) {
                        throw new AssertionError(
                            "ChatStream.close waited for the transport timeout: "
                                + closeMillis + " ms"
                        );
                    }
                    try {
                        if (pendingRead.get(2, TimeUnit.SECONDS)) {
                            throw new AssertionError(
                                "Cancelled stream unexpectedly produced an event"
                            );
                        }
                    } catch (ExecutionException expected) {
                        // A cancelled native read may surface as a transport error.
                    } catch (TimeoutException error) {
                        throw new AssertionError("Cancelled stream read did not return", error);
                    }
                }
                agent.close();
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while testing stream cancellation", error);
            } finally {
                server.close();
                executor.shutdownNow();
            }
            try {
                serverTask.get(2, TimeUnit.SECONDS);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while stopping fake server", error);
            } catch (ExecutionException | TimeoutException error) {
                throw new IOException("Fake server did not stop after stream cancellation", error);
            }
        }
    }

    private static void verifyChatStreamTotalDeadline() throws IOException {
        try (ServerSocket server = new ServerSocket(0)) {
            ExecutorService executor = Executors.newSingleThreadExecutor();
            Future<?> serverTask = executor.submit(() -> {
                try (Socket client = server.accept()) {
                    readHttpRequestHeaders(client.getInputStream());
                    var output = client.getOutputStream();
                    output.write(
                        ("HTTP/1.1 200 OK\r\n"
                            + "Transfer-Encoding: chunked\r\n"
                            + "Connection: keep-alive\r\n\r\n"
                            + "10\r\n")
                            .getBytes(StandardCharsets.US_ASCII)
                    );
                    output.flush();
                    while (true) {
                        output.write('x');
                        output.flush();
                        Thread.sleep(100);
                    }
                } catch (IOException expectedAfterClientClose) {
                    // Closing the timed-out stream ends the local server connection.
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                }
            });

            try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                    "model", "deadline-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                )).build())
                .enableAitherons()
                .timeoutSeconds(5)
                .totalTimeoutSeconds(1.5)
                .build()
                .start()) {
                Aitheron agent = runtime.createAitheron(
                    AitheronConfig.builder()
                        .name("deadline-test")
                        .build()
                );
                long readStarted = System.nanoTime();
                try (ChatStream stream = agent.chatStream(
                    ChatMessage.user("Keep sending partial data.")
                )) {
                    stream.next();
                    throw new AssertionError(
                        "Trickling response unexpectedly completed a stream event"
                    );
                } catch (RuntimeException expected) {
                    long elapsedMillis = TimeUnit.NANOSECONDS.toMillis(
                        System.nanoTime() - readStarted
                    );
                    if (!expected.toString().contains("timed out")
                        && !expected.toString().contains("total_timeout_ms")) {
                        throw new AssertionError(
                            "Stream failed for a reason other than its deadline",
                            expected
                        );
                    }
                    if (elapsedMillis < 500 || elapsedMillis > 4000) {
                        throw new AssertionError(
                            "Total stream deadline was not enforced: "
                                + elapsedMillis + " ms"
                        );
                    }
                }
                agent.close();
            } finally {
                server.close();
                executor.shutdownNow();
            }
            try {
                serverTask.get(2, TimeUnit.SECONDS);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                throw new IOException("Interrupted while stopping deadline server", error);
            } catch (ExecutionException | TimeoutException error) {
                throw new IOException("Deadline server did not stop", error);
            }
        }
    }

    private static void readHttpRequestHeaders(InputStream request) throws IOException {
        int matched = 0;
        byte[] headerEnd = { '\r', '\n', '\r', '\n' };
        while (matched < headerEnd.length) {
            int value = request.read();
            if (value < 0) {
                throw new IOException("Client closed before sending HTTP headers");
            }
            matched = value == headerEnd[matched] ? matched + 1
                : value == headerEnd[0] ? 1 : 0;
        }
    }

    interface StaleIdentityExtension {
        String EXTENSION_NAME = "example.java-identity";
        String EXTENSION_VERSION = "1.0.0";
        int EXTENSION_COMPATIBILITY = 1;
        Object ping();
    }

    interface MatchingIdentityExtension {
        String EXTENSION_NAME = "example.java-identity";
        String EXTENSION_VERSION = "2.0.0";
        int EXTENSION_COMPATIBILITY = 1;
        Object ping();
    }

    // A generated interface whose identity diverges from the
    // extension package must fail before initialize runs, leaving
    // nothing loaded, so the same Runtime can load the extension
    // through a matching interface afterwards.
    private static void verifyStaleInterfaceFailsBeforeInitialize()
        throws IOException {
        Path extension = Files.createTempDirectory(
            "aither-test-identity-extension-");
        Path marker = extension.resolve("initialized.txt");
        Files.writeString(
            extension.resolve("manifest.lua"),
            "return {\n"
                + "    name = \"example.java-identity\",\n"
                + "    version = \"2.0.0\",\n"
                + "    aither_version = \"0.9.0\",\n"
                + "    compatibility = 1,\n"
                + "    entrypoint = \"init\",\n"
                + "    functions = \"functions\"\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        Files.writeString(
            extension.resolve("functions.lua"),
            "return {\n"
                + "    ping = {\n"
                + "        params = {},\n"
                + "        returns = { type = \"table\", fields = {"
                + " ok = \"boolean\" } }\n"
                + "    }\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        Files.writeString(
            extension.resolve("init.lua"),
            "return {\n"
                + "    initialize = function(runtime, config)\n"
                + "        local file = io.open(config.marker, \"w\")\n"
                + "        file:write(\"initialized\")\n"
                + "        file:close()\n"
                + "        return {\n"
                + "            ping = function(arguments)\n"
                + "                return { ok = true }\n"
                + "            end\n"
                + "        }\n"
                + "    end\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        String manifest = extension.resolve("manifest.lua").toString();
        Map<String, Object> config =
            Map.of("marker", marker.toAbsolutePath().toString());
        try (AitherRuntime runtime = AitherRuntime.builder().build()) {
            try {
                runtime.loadExtension(
                    manifest, config, StaleIdentityExtension.class);
                throw new AssertionError(
                    "Stale interface load should have failed");
            } catch (IllegalStateException divergence) {
                if (!divergence.getMessage().contains("extension version")) {
                    throw divergence;
                }
            }
            if (Files.exists(marker)) {
                throw new AssertionError(
                    "Stale interface load ran initialize");
            }
            if (runtime.extensionDeclaration("example.java-identity")
                    != null) {
                throw new AssertionError(
                    "Stale interface load left the extension loaded");
            }
            MatchingIdentityExtension handle = runtime.loadExtension(
                manifest, config, MatchingIdentityExtension.class);
            if (!Files.exists(marker)) {
                throw new AssertionError(
                    "Matching interface load did not run initialize");
            }
            runtime.start();
            Object result = handle.ping();
            if (!(result instanceof Map<?, ?> map)
                    || !Boolean.TRUE.equals(map.get("ok"))) {
                throw new AssertionError(
                    "Matching interface handle did not dispatch ping");
            }
        }
    }

    private static void createTemporaryExtension(Path extensionPath, String name)
        throws IOException {
        Files.createDirectories(extensionPath);
        Files.writeString(
            extensionPath.resolve("manifest.lua"),
            "return {\n"
                + "    name = \"" + name + "\",\n"
                + "    version = \"1.0.0\",\n"
                + "    aither_version = \"0.7.0\",\n"
                + "    compatibility = 1,\n"
                + "    entrypoint = \"init\"\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        Files.writeString(
            extensionPath.resolve("init.lua"),
            "return {\n"
                + "    initialize = function(runtime, config)\n"
                + "        local prefix = config.prefix or \"\"\n"
                + "        return {\n"
                + "            echo = function(arguments)\n"
                + "                return {\n"
                + "                    message = prefix .. arguments.message,\n"
                + "                    runtime_state = runtime:status()\n"
                + "                }\n"
                + "            end\n"
                + "        }\n"
                + "    end\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
    }

    private static void createTemporaryDeclaredExtension(Path extensionPath)
        throws IOException {
        Files.createDirectories(extensionPath);
        Files.writeString(
            extensionPath.resolve("manifest.lua"),
            "return {\n"
                + "    name = \"example.java-declared\",\n"
                + "    version = \"1.0.0\",\n"
                + "    aither_version = \"0.7.0\",\n"
                + "    compatibility = 1,\n"
                + "    entrypoint = \"init\",\n"
                + "    functions = \"functions\"\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        Files.writeString(
            extensionPath.resolve("functions.lua"),
            "return {\n"
                + "    config = {\n"
                + "        params = {},\n"
                + "        returns = { type = \"table\", fields = {"
                + " port = { type = \"integer\", min = 1, max = 65535 } } }\n"
                + "    }\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
        Files.writeString(
            extensionPath.resolve("init.lua"),
            "return {\n"
                + "    initialize = function(runtime, config)\n"
                + "        return {\n"
                + "            config = function(arguments)\n"
                + "                return { port = 9464 }\n"
                + "            end,\n"
                + "            ping = function(arguments)\n"
                + "                return { pong = true }\n"
                + "            end\n"
                + "        }\n"
                + "    end\n"
                + "}\n",
            StandardCharsets.UTF_8
        );
    }

    private static void verifyNativeRuntimeDirectoryCleanup() throws IOException {
        Path tempDirectory = Files.createTempDirectory("aither-loader-cleanup-test-");
        Path staleDirectory = tempDirectory.resolve(
            NativeRuntimeLoader.TEMP_DIRECTORY_PREFIX + "stale"
        );
        Path activeDirectory = tempDirectory.resolve(
            NativeRuntimeLoader.TEMP_DIRECTORY_PREFIX + "active"
        );
        Path unownedDirectory = tempDirectory.resolve(
            NativeRuntimeLoader.TEMP_DIRECTORY_PREFIX + "unowned"
        );
        Path nestedLibrary = staleDirectory.resolve("native/library.dll");
        try {
            Files.createDirectories(nestedLibrary.getParent());
            Files.writeString(nestedLibrary, "stale");
            Files.writeString(
                staleDirectory.resolve(NativeRuntimeLoader.OWNER_MARKER),
                Long.toString(Long.MAX_VALUE),
                StandardCharsets.US_ASCII
            );
            Files.createDirectories(activeDirectory);
            Files.writeString(
                activeDirectory.resolve(NativeRuntimeLoader.OWNER_MARKER),
                Long.toString(ProcessHandle.current().pid()),
                StandardCharsets.US_ASCII
            );
            Files.createDirectories(unownedDirectory);

            NativeRuntimeLoader.cleanupStaleDirectories(tempDirectory);

            if (Files.exists(staleDirectory)) {
                throw new AssertionError("Stale native runtime directory was not removed");
            }
            if (!Files.isDirectory(activeDirectory) || !Files.isDirectory(unownedDirectory)) {
                throw new AssertionError("Active or unowned temp directory was removed");
            }
        } finally {
            Files.deleteIfExists(nestedLibrary);
            Files.deleteIfExists(staleDirectory.resolve(NativeRuntimeLoader.OWNER_MARKER));
            Files.deleteIfExists(staleDirectory.resolve("native"));
            Files.deleteIfExists(staleDirectory);
            Files.deleteIfExists(activeDirectory.resolve(NativeRuntimeLoader.OWNER_MARKER));
            Files.deleteIfExists(activeDirectory);
            Files.deleteIfExists(unownedDirectory);
            Files.deleteIfExists(tempDirectory);
        }
    }

    private static void deleteTemporaryExtension(Path extensionPath) throws IOException {
        Files.deleteIfExists(extensionPath.resolve("init.lua"));
        Files.deleteIfExists(extensionPath.resolve("manifest.lua"));
        Files.deleteIfExists(extensionPath.resolve("functions.lua"));
        Files.deleteIfExists(extensionPath);
    }

    // Native handle lifecycle under failure (issue #240): volume
    // create/destroy of Runtimes and Aitherons, use-after-close
    // rejected with structured state errors, and Runtime close racing
    // a pending async chat and its cancellation. A lifecycle bug here
    // is use-after-free or double-free, so completion within a bound
    // and exactly one terminal future state are the assertions.
    private static void verifyNativeLifecycleStress() throws IOException {
        for (int cycle = 0; cycle < 25; cycle++) {
            AitherRuntime runtime = AitherRuntime.builder()
                .enableAitherons()
                .maxResidentAitherons(1)
                .runtimeBootstrap("sdks/test-fixtures/lua/echo_bootstrap.lua")
                .hostConfiguration(Map.of(
                    "model", "host-selected-echo-model",
                    "expected_instructions", "You are a test assistant."
                ))
                .build()
                .start();
            for (int index = 0; index < 4; index++) {
                Aitheron aitheron = runtime.createAitheron(
                    AitheronConfig.builder()
                        .name("assistant")
                        .instructions("You are a test assistant.")
                        .build()
                );
                ChatResponse response = aitheron.chat(
                    ChatMessage.user("cycle " + cycle + "-" + index)
                );
                if (!("1:cycle " + cycle + "-" + index)
                    .equals(response.message().content())) {
                    throw new AssertionError(
                        "Lifecycle volume chat returned unexpected content"
                    );
                }
                aitheron.close();
                aitheron.close();
                assertIllegalState(
                    () -> aitheron.chat(ChatMessage.user("closed")),
                    "Aitheron has been closed"
                );
            }
            Aitheron orphan = runtime.createAitheron(
                AitheronConfig.builder()
                    .name("assistant")
                    .instructions("You are a test assistant.")
                    .build()
            );
            runtime.close();
            runtime.close();
            if (!runtime.isClosed()) {
                throw new AssertionError("Runtime did not report closed");
            }
            assertIllegalState(
                () -> runtime.createAitheron(
                    AitheronConfig.builder().name("late").build()),
                "closed"
            );
            assertIllegalState(
                () -> runtime.invoke("echo", "late"),
                "closed"
            );
            assertIllegalState(
                () -> orphan.chat(ChatMessage.user("late")),
                "closed"
            );
            orphan.close();
        }

        // Close racing a pending async chat, and cancellation racing
        // destruction: the fake provider accepts and never answers.
        for (int cycle = 0; cycle < 5; cycle++) {
            try (ServerSocket server = new ServerSocket(0)) {
                CountDownLatch requestReceived = new CountDownLatch(1);
                ExecutorService executor = Executors.newFixedThreadPool(3);
                Future<?> serverTask = executor.submit(() -> {
                    try (Socket client = server.accept()) {
                        readHttpRequestHeaders(client.getInputStream());
                        requestReceived.countDown();
                        while (client.getInputStream().read() >= 0) {
                        }
                    } catch (IOException expectedAfterClose) {
                        // Closing the native worker socket is the
                        // expected shutdown signal.
                    }
                    return null;
                });
                AitherRuntime runtime = AitherRuntime.builder()
                    .chatProvider(ChatProviderConfig.builder("ollama").options(Map.of(
                        "model", "lifecycle-test",
                        "base_url",
                        "http://127.0.0.1:" + server.getLocalPort()
                    )).build())
                    .enableAitherons()
                    .timeoutSeconds(30)
                    .totalTimeoutSeconds(60)
                    .concurrency(1, 0, 1)
                    .build()
                    .start();
                try {
                    Aitheron agent = runtime.createAitheron(
                        AitheronConfig.builder().name("lifecycle").build()
                    );
                    CompletableFuture<ChatResponse> pending =
                        agent.chatAsync(ChatMessage.user("never answered"));
                    if (!requestReceived.await(3, TimeUnit.SECONDS)) {
                        throw new AssertionError(
                            "Pending chat did not reach the fake provider"
                        );
                    }
                    Future<?> closing = executor.submit(() -> {
                        runtime.close();
                        return null;
                    });
                    if (cycle % 2 == 1) {
                        // Cancellation racing destruction must not
                        // double-complete or wedge either side.
                        pending.cancel(true);
                    }
                    closing.get(10, TimeUnit.SECONDS);
                    try {
                        pending.get(5, TimeUnit.SECONDS);
                        throw new AssertionError(
                            "Pending chat succeeded after Runtime close"
                        );
                    } catch (ExecutionException
                        | java.util.concurrent.CancellationException expected) {
                        // Exactly one terminal state: failed or cancelled.
                    }
                    if (!pending.isDone()) {
                        throw new AssertionError(
                            "Pending chat never reached a terminal state"
                        );
                    }
                    agent.close();
                    runtime.close();
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new IOException(
                        "Interrupted during lifecycle stress", error);
                } catch (ExecutionException | TimeoutException error) {
                    throw new IOException(
                        "Runtime close racing pending chat did not finish",
                        error);
                } finally {
                    server.close();
                    executor.shutdownNow();
                }
                awaitServerTask(
                    serverTask, "Fake lifecycle provider did not stop");
            }
        }
    }

    private static void assertIllegalState(Runnable operation, String expectedMessage) {
        try {
            operation.run();
        } catch (IllegalStateException error) {
            if (error.getMessage().contains(expectedMessage)) {
                return;
            }
            throw new AssertionError("Unexpected error message: " + error.getMessage(), error);
        }
        throw new AssertionError("Expected IllegalStateException containing: " + expectedMessage);
    }

    private static void assertIllegalArgument(Runnable operation, String expectedMessage) {
        try {
            operation.run();
        } catch (IllegalArgumentException error) {
            if (error.getMessage() != null && error.getMessage().contains(expectedMessage)) {
                return;
            }
            throw new AssertionError("Unexpected error message: " + error.getMessage(), error);
        }
        throw new AssertionError(
            "Expected IllegalArgumentException containing: " + expectedMessage
        );
    }
}
