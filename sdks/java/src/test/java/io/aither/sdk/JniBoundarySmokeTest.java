package io.aither.sdk;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;

public final class JniBoundarySmokeTest {
    public static void main(String[] args) throws IOException {
        String input = "Olá, mundo 🌍";
        try (AitherRuntime ignored = AitherRuntime.builder().build()) {
        }

        try (AitherRuntime ignored = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .build()
            .start()) {
        }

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
            .maxAgents(1)
            .runtimeBootstrap("sdks/test-fixtures/lua/echo_bootstrap.lua")
            .hostConfiguration(Map.of(
                "model", "host-selected-echo-model",
                "expected_instructions", "You are a test assistant."
            ))
            .build()) {
            assertIllegalState(
                () -> runtime.createAgent(AitherRuntime.AgentConfig.builder()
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

            AitherRuntime.AgentConfig agentConfig = AitherRuntime.AgentConfig.builder()
                .name("assistant")
                .instructions("You are a test assistant.")
                .build();
            AitherRuntime.Agent agent = runtime.createAgent(
                agentConfig
            );
            assertIllegalState(
                () -> runtime.createAgent(AitherRuntime.AgentConfig.builder()
                    .name("overflow")
                    .build()),
                "Maximum number of active agents"
            );

            AitherRuntime.ChatResponse response = agent.chat(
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

            AitherRuntime.ChatResponse continued = agent.chat(
                AitherRuntime.ChatMessage.user("second turn")
            );
            if (!"2:second turn".equals(continued.message().content())) {
                throw new AssertionError("Agent did not preserve its in-memory chat history");
            }
            agent.clearHistory();
            AitherRuntime.ChatResponse reset = agent.chat(
                AitherRuntime.ChatMessage.user("after reset")
            );
            if (!"1:after reset".equals(reset.message().content())) {
                throw new AssertionError("Agent history was not cleared");
            }
            StringBuilder streamedContent = new StringBuilder();
            AitherRuntime.ChatResponse streamedResponse = null;
            try (ChatStream stream = agent.chatStream(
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
                throw new AssertionError("Agent chat stream did not deliver chunks and completion");
            }
            AitherRuntime.ChatResponse afterStream = agent.chat(
                AitherRuntime.ChatMessage.user("after stream")
            );
            if (!"3:after stream".equals(afterStream.message().content())) {
                throw new AssertionError("Agent history did not include the streamed response");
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
            agent.close();
            agent.close();
            assertIllegalState(
                () -> agent.chat(AitherRuntime.ChatMessage.user("closed")),
                "Agent has been closed"
            );
            try (AitherRuntime.Agent replacement = runtime.createAgent(agentConfig)) {
                if (!"assistant".equals(replacement.name())) {
                    throw new AssertionError("Replacement agent configuration was not retained");
                }
            }

            AitherRuntime.Embedding embedding = runtime.embed(input);
            if (!"host-selected-echo-model".equals(embedding.model())
                || embedding.dimensions() != 2
                || embedding.vector().get(0) != input.getBytes(StandardCharsets.UTF_8).length
                || embedding.vector().get(1) != 0.5) {
                throw new AssertionError("Embedding response was not converted to its Java type");
            }
        }

        System.out.println(
            "Java/JNI extension loading, agent lifecycle, history, and UTF-8 smoke test passed."
        );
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
