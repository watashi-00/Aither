package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.error.AitherException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class AsyncToolTest {

    @Test
    void submitsCompletesAndPollsAsyncTool() {
        String modulePath = fixturePath("async_tool_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("async-tool-test")
                .build())
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            long id = runtime.submitAsyncTool(Map.of(
                "name", "slow_host_tool",
                "arguments", Map.of("x", 1),
                "timeout_ms", 5000
            ));
            assertTrue(id > 0);

            assertTrue(runtime.completeAsyncTool(id, Map.of("result", "done"), null));

            List<AsyncToolResult> results = runtime.pollAsyncTools();
            assertEquals(1, results.size());
            AsyncToolResult result = results.get(0);
            assertEquals(id, result.id());
            assertEquals("slow_host_tool", result.name());
            assertEquals(AsyncToolResult.AsyncToolState.SUCCEEDED, result.state());
            runtime.drainAsyncEvents();
        }
    }

    @Test
    void cancelsAsyncTool() {
        String modulePath = fixturePath("async_tool_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("async-tool-test")
                .build())
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            long id = runtime.submitAsyncTool(Map.of(
                "name", "cancellable_tool",
                "arguments", Map.of(),
                "timeout_ms", 5000
            ));
            assertTrue(id > 0);

            assertTrue(runtime.cancelAsyncTool(id));

            List<AsyncToolResult> results = runtime.pollAsyncTools();
            assertEquals(0, results.size());
            runtime.drainAsyncEvents();
        }
    }

    @Test
    void submitsAsyncStorage() {
        String modulePath = fixturePath("async_tool_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("async-tool-test")
                .build())
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            long id = runtime.submitAsyncStorage(Map.of(
                "capability", "session_store",
                "operation", "get",
                "arguments", Map.of("session_id", "sess-1"),
                "timeout_ms", 5000
            ));
            assertTrue(id > 0);

            assertTrue(runtime.completeAsyncTool(id, Map.of("data", "session-value"), null));

            List<AsyncToolResult> results = runtime.pollAsyncTools();
            assertEquals(1, results.size());
            AsyncToolResult result = results.get(0);
            assertEquals(id, result.id());
            assertEquals("session_store", result.capability());
            assertEquals(AsyncToolResult.AsyncToolState.SUCCEEDED, result.state());
            runtime.drainAsyncEvents();
        }
    }

    @Test
    void rejectsMissingConcurrency() {
        String modulePath = fixturePath("async_tool_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("async-tool-test")
                .build())
            .build()
            .start()) {

            assertThrows(
                AitherException.class,
                () -> runtime.submitAsyncTool(Map.of(
                    "name", "test",
                    "arguments", Map.of(),
                    "timeout_ms", 5000
                ))
            );
        }
    }

    @Test
    void rejectsInvalidRequest() {
        String modulePath = fixturePath("async_tool_provider.lua").toString();
        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider(ChatProviderConfig.builder("custom")
                .modulePath(modulePath)
                .model("async-tool-test")
                .build())
            .concurrency(4, 4, 4, 65536)
            .build()
            .start()) {

            assertThrows(
                NullPointerException.class,
                () -> runtime.submitAsyncTool(null)
            );
            assertThrows(
                NullPointerException.class,
                () -> runtime.submitAsyncStorage(null)
            );
            runtime.drainAsyncEvents();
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
