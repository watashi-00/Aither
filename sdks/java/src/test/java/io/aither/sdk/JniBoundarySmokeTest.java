package io.aither.sdk;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

public final class JniBoundarySmokeTest {
    public static void main(String[] args) throws IOException {
        verifyNativeRuntimeDirectoryCleanup();

        String input = "Olá, mundo 🌍";
        try (AitherRuntime ignored = AitherRuntime.builder().build()) {
        }

        try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
            try {
                runtime.createAitheron(AitherRuntime.AitheronConfig.builder()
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

        Path extensionRoot = Files.createTempDirectory("aither-test-extension-root-");
        Path firstExtension = extensionRoot.resolve("first");
        Path secondExtension = extensionRoot.resolve("second");
        try {
            createTemporaryExtension(firstExtension, "example.java-first");
            createTemporaryExtension(secondExtension, "example.java-second");

            try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
                Object extensionInfo = runtime.invoke(
                    "load_extension",
                    firstExtension.resolve("manifest.lua").toString(),
                    Map.of("prefix", "jni:")
                );
                if (!(extensionInfo instanceof Map<?, ?> metadata)
                    || !"example.java-first".equals(metadata.get("name"))
                    || !"ACTIVE".equals(metadata.get("state"))) {
                    throw new AssertionError(
                        "Lua extension did not load through generic invocation"
                    );
                }

                Object extensionResponse = runtime.invoke(
                    "invoke_extension",
                    "example.java-first",
                    "echo",
                    Map.of("message", input)
                );
                if (!(extensionResponse instanceof Map<?, ?> response)
                    || !("jni:" + input).equals(response.get("message"))
                    || !"RUNNING".equals(response.get("runtime_state"))) {
                    throw new AssertionError(
                        "Lua extension call did not cross the generic JNI boundary"
                    );
                }
            }

            try (AitherRuntime runtime = AitherRuntime.builder().build().start()) {
                Object loaded = runtime.invoke("load_extensions", extensionRoot.toString());
                if (!(loaded instanceof List<?> extensions)
                    || extensions.size() != 2
                    || !(extensions.get(0) instanceof Map<?, ?> firstMetadata)
                    || !"example.java-first".equals(firstMetadata.get("name"))
                    || !(extensions.get(1) instanceof Map<?, ?> secondMetadata)
                    || !"example.java-second".equals(secondMetadata.get("name"))) {
                    throw new AssertionError(
                        "Multiple Lua extensions were not discovered through generic invocation"
                    );
                }

                Object extensionResponse = runtime.invoke(
                    "invoke_extension",
                    "example.java-second",
                    "echo",
                    Map.of("message", input)
                );
                if (!(extensionResponse instanceof Map<?, ?> response)
                    || !input.equals(response.get("message"))) {
                    throw new AssertionError("Discovered Lua extension could not be invoked");
                }
            }
        } finally {
            deleteTemporaryExtension(firstExtension);
            deleteTemporaryExtension(secondExtension);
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
                () -> runtime.createAitheron(AitherRuntime.AitheronConfig.builder()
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

            AitherRuntime.AitheronConfig aitheronConfig = AitherRuntime.AitheronConfig.builder()
                .name("assistant")
                .instructions("You are a test assistant.")
                .build();
            AitherRuntime.Aitheron aitheron = runtime.createAitheron(aitheronConfig);
            assertIllegalState(
                () -> runtime.createAitheron(AitherRuntime.AitheronConfig.builder()
                    .name("overflow")
                    .build()),
                "Maximum number of resident Aitherons"
            );

            AitherRuntime.ChatResponse response = aitheron.chat(
                AitherRuntime.ChatMessage.user(input)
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

            AitherRuntime.ChatResponse continued = aitheron.chat(
                AitherRuntime.ChatMessage.user("second turn")
            );
            if (!"2:second turn".equals(continued.message().content())) {
                throw new AssertionError("Aitheron did not preserve its in-memory chat history");
            }
            aitheron.clearHistory();
            AitherRuntime.ChatResponse reset = aitheron.chat(
                AitherRuntime.ChatMessage.user("after reset")
            );
            if (!"1:after reset".equals(reset.message().content())) {
                throw new AssertionError("Aitheron history was not cleared");
            }
            StringBuilder streamedContent = new StringBuilder();
            AitherRuntime.ChatResponse streamedResponse = null;
            try (ChatStream stream = aitheron.chatStream(
                AitherRuntime.ChatMessage.user("streamed turn")
            )) {
                for (AitherRuntime.ChatStreamEvent event : stream) {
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
            AitherRuntime.ChatResponse afterStream = aitheron.chat(
                AitherRuntime.ChatMessage.user("after stream")
            );
            if (!"3:after stream".equals(afterStream.message().content())) {
                throw new AssertionError("Aitheron history did not include the streamed response");
            }
            AitherRuntime.ChatResponse boundedHistory = aitheron.chat(
                AitherRuntime.ChatMessage.user("after history limit")
            );
            if (!"3:after history limit".equals(boundedHistory.message().content())) {
                throw new AssertionError(
                    "Aitheron history limit returned " + boundedHistory.message().content()
                );
            }
            StringBuilder directStreamContent = new StringBuilder();
            try (ChatStream stream = runtime.chatStream(List.of(
                AitherRuntime.ChatMessage.system("You are a test assistant."),
                AitherRuntime.ChatMessage.user("direct stream")
            ))) {
                for (AitherRuntime.ChatStreamEvent event : stream) {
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
                () -> aitheron.chat(AitherRuntime.ChatMessage.user("closed")),
                "Aitheron has been closed"
            );
            try (AitherRuntime.Aitheron replacement = runtime.createAitheron(
                AitherRuntime.AitheronConfig.builder()
                    .name(aitheronConfig.name())
                    .instructions(aitheronConfig.instructions())
                    .build()
            )) {
                if (!"assistant".equals(replacement.name())) {
                    throw new AssertionError("Replacement Aitheron configuration was not retained");
                }
            }

            AitherRuntime.Embedding embedding = runtime.embed(input);
            if (!"host-selected-echo-model".equals(embedding.model())
                || embedding.dimensions() != 2
                || embedding.vector().get(0) != input.getBytes(StandardCharsets.UTF_8).length
                || embedding.vector().get(1) != 0.5) {
                throw new AssertionError("Embedding response was not converted to its Java type");
            }
            List<AitherRuntime.Embedding> embeddingBatch = runtime.embedMany(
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

        System.out.println(
            "Java/JNI lifecycle, chat, embeddings, retrieval, and UTF-8 smoke tests passed."
        );
    }

    private static void verifyCustomProviderModulePath() throws IOException {
        String modulePath = Path.of(
            "src",
            "tests",
            "fixtures",
            "custom_chat_provider.lua"
        ).toAbsolutePath().toString();
        String vectorStorePath = Path.of(
            "src",
            "tests",
            "fixtures",
            "memory_vector_store.lua"
        ).toAbsolutePath().toString();

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(AitherRuntime.ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("custom-java-chat")
                .build())
            .embeddingProvider(AitherRuntime.EmbeddingProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("custom-java-embedding")
                .build())
            .vectorStore(AitherRuntime.VectorStoreConfig.builder("custom")
                .modulePath(vectorStorePath)
                .build())
            .build()
            .start()) {
            AitherRuntime.ChatResponse response = runtime.chatWithOptions(
                List.of(AitherRuntime.ChatMessage.user("hello from Java")),
                AitherRuntime.ChatOptions.builder()
                    .option("temperature", 0.2)
                    .build()
            );
            if (!"custom-java-chat".equals(response.model())
                || !"custom:hello from Java".equals(response.message().content())) {
                throw new AssertionError("Custom chat provider module was not loaded");
            }

            AitherRuntime.Embedding embedding = runtime.embed("custom");
            if (!"custom-java-embedding".equals(embedding.model())
                || embedding.dimensions() != 1
                || embedding.vector().get(0) != 6) {
                throw new AssertionError("Custom embedding provider module was not loaded");
            }

            List<AitherRuntime.Document> documents = List.of(
                AitherRuntime.Document.builder()
                    .id("first")
                    .text("first")
                    .metadata("source", "one")
                    .build(),
                AitherRuntime.Document.builder()
                    .id("second")
                    .text("second")
                    .metadata("source", "two")
                    .build()
            );
            if (runtime.indexDocuments(documents) != 2) {
                throw new AssertionError("Java retrieval did not report the indexed count");
            }
            List<AitherRuntime.VectorSearchResult> results = runtime.retrieve("query", 1);
            if (results.size() != 1
                || !"second".equals(results.get(0).document().id())
                || !"two".equals(results.get(0).document().metadata().get("source"))
                || results.get(0).score() != 30) {
                throw new AssertionError(
                    "Java retrieval did not preserve the store ranking and metadata"
                );
            }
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
                .chatProvider("ollama", Map.of(
                    "model", "async-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                ))
                .enableAitherons()
                .maxResidentAitherons(2)
                .concurrency(2, 0, 2)
                .build()
                .start()) {
                AitherRuntime.Aitheron firstAitheron = runtime.createAitheron(
                    AitherRuntime.AitheronConfig.builder().name("first").build()
                );
                AitherRuntime.Aitheron secondAitheron = runtime.createAitheron(
                    AitherRuntime.AitheronConfig.builder().name("second").build()
                );
                CompletableFuture<AitherRuntime.ChatResponse> first = firstAitheron.chatAsync(
                    AitherRuntime.ChatMessage.user("first request")
                );
                CompletableFuture<AitherRuntime.ChatResponse> second = secondAitheron.chatAsync(
                    AitherRuntime.ChatMessage.user("second request")
                );
                if (!requestsReceived.await(3, TimeUnit.SECONDS)) {
                    throw new AssertionError(
                        "Async Aitheron requests did not overlap at the fake provider"
                    );
                }
                releaseResponses.countDown();
                AitherRuntime.ChatResponse firstResponse = first.get(5, TimeUnit.SECONDS);
                AitherRuntime.ChatResponse secondResponse = second.get(5, TimeUnit.SECONDS);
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
                .chatProvider("ollama", Map.of(
                    "model", "async-cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                ))
                .enableAitherons()
                .timeoutSeconds(10)
                .concurrency(1, 0, 1)
                .build()
                .start()) {
                AitherRuntime.Aitheron agent = runtime.createAitheron(
                    AitherRuntime.AitheronConfig.builder().name("cancellation").build()
                );
                CompletableFuture<AitherRuntime.ChatResponse> response = agent.chatAsync(
                    AitherRuntime.ChatMessage.user("cancel this request")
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
                .chatProvider("ollama", Map.of(
                    "model", "cancellation-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                ))
                .enableAitherons()
                .timeoutSeconds(10)
                .totalTimeoutSeconds(20)
                .build()
                .start()) {
                AitherRuntime.Aitheron agent = runtime.createAitheron(
                    AitherRuntime.AitheronConfig.builder()
                        .name("cancellation-test")
                        .build()
                );
                try (ChatStream stream = agent.chatStream(
                    AitherRuntime.ChatMessage.user("Wait for a response.")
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
                .chatProvider("ollama", Map.of(
                    "model", "deadline-test",
                    "base_url", "http://127.0.0.1:" + server.getLocalPort()
                ))
                .enableAitherons()
                .timeoutSeconds(5)
                .totalTimeoutSeconds(1.5)
                .build()
                .start()) {
                AitherRuntime.Aitheron agent = runtime.createAitheron(
                    AitherRuntime.AitheronConfig.builder()
                        .name("deadline-test")
                        .build()
                );
                long readStarted = System.nanoTime();
                try (ChatStream stream = agent.chatStream(
                    AitherRuntime.ChatMessage.user("Keep sending partial data.")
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

    private static void createTemporaryExtension(Path extensionPath, String name)
        throws IOException {
        Files.createDirectories(extensionPath);
        Files.writeString(
            extensionPath.resolve("manifest.lua"),
            "return {\n"
                + "    name = \"" + name + "\",\n"
                + "    version = \"1.0.0\",\n"
                + "    aither_api = 1,\n"
                + "    entrypoint = \"init.lua\"\n"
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
        Files.deleteIfExists(extensionPath);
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
}
