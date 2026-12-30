package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.error.AitherException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class AitherToolTest {
    @Test
    void buildsDescriptorAndExecutesSuccessHandler() {
        AitherTool tool = AitherTool.builder("get_order")
            .description("Look up an order")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("id", Map.of("type", "string")),
                "required", List.of("id")
            ))
            .timeoutMillis(500)
            .handler(arguments -> Map.of("status", "paid", "id", arguments.get("id")))
            .build();

        assertEquals("get_order", tool.name());
        assertEquals("paid", ((Map<?, ?>) tool.execute(Map.of("id", "order-42")))
            .get("status"));
        assertEquals("get_order", tool.descriptorMap().get("name"));
    }

    @Test
    void rejectsMissingHandlerAndInvalidSchemaShape() {
        assertThrows(AitherException.class, () ->
            AitherTool.builder("missing_handler").build()
        );
        assertThrows(IllegalArgumentException.class, () ->
            AitherTool.builder("bad_schema")
                .inputSchema(Map.of("type", "array"))
                .handler(arguments -> "unused")
                .build()
        );
    }

    @Test
    void failureCarriesStructuredCode() {
        AitherTool tool = AitherTool.builder("failing_tool")
            .handler(arguments -> {
                throw new AitherTool.Failure("order_not_found", "The order was not found");
            })
            .build();

        AitherTool.Failure failure = assertThrows(
            AitherTool.Failure.class,
            () -> tool.execute(Map.of())
        );
        assertEquals("order_not_found", failure.code());
        assertEquals("The order was not found", failure.getMessage());
    }

    @Test
    void dispatchesHostToolResultsThroughChatStreamsAndSynchronousChat() {
        String modulePath = fixturePath("host_tool_chat_provider.lua").toString();
        AitherTool tool = AitherTool.builder("lookup_host_value")
            .description("Return a Java-owned value")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("request", Map.of("type", "string")),
                "required", List.of("request")
            ))
            .handler(arguments -> {
                String request = (String) arguments.get("request");
                if ("failure".equals(request)) {
                    throw new AitherTool.Failure("value_unavailable", "No value is available");
                }
                return Map.of("value", "java-result-" + request);
            })
            .build();

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("host-tool-dispatch-test")
                .build())
            .tool(tool)
            .build()
            .start()) {
            ChatResponse streamedResponse = null;
            try (ChatStream stream = runtime.chatStream(List.of(ChatMessage.user("success")))) {
                while (stream.hasNext()) {
                    ChatStreamEvent event = stream.next();
                    assertTrue(
                        event.type() == ChatStreamEvent.Type.DELTA || event.type() == ChatStreamEvent.Type.COMPLETED,
                        "internal host tool requests must not escape as public stream events"
                    );
                    if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                        streamedResponse = event.response();
                    }
                }
            }
            assertNotNull(streamedResponse);
            assertTrue(String.valueOf(streamedResponse.message().content())
                .contains("java-result-success"));

            ChatResponse failedResponse = runtime.chat(List.of(ChatMessage.user("failure")));
            String failureContent = String.valueOf(failedResponse.message().content());
            assertTrue(failureContent.contains("value_unavailable"));
            assertTrue(failureContent.contains("No value is available"));
        }
    }

    private static Path fixturePath(String name) {
        Path directory = Path.of("").toAbsolutePath();
        while (directory != null) {
            Path candidate = directory.resolve(Path.of("tests", "fixtures", "lua", name));
            if (Files.isRegularFile(candidate)) {
                return candidate;
            }
            directory = directory.getParent();
        }
        throw new IllegalStateException("Could not locate Lua test fixture: " + name);
    }
}
