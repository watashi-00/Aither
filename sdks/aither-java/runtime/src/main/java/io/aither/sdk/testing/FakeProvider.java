package io.aither.sdk.testing;

import io.aither.sdk.chat.ChatProviderConfig;
import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * Deterministic fake-provider configuration for tests.
 *
 * <p>The fake provider lives in the shared Lua Runtime
 * ({@code provider = "fake"}); this helper only builds the
 * JSON-compatible provider configuration, so scripted scenarios behave
 * identically in every SDK and never touch the network. Each script step
 * is consumed by one chat or chat-stream attempt: a content response, a
 * tool call for the Runtime tool loop, streaming deltas, a scripted
 * error, or simulated latency. See {@code docs/testing.md} in the
 * repository for the full step contract.</p>
 *
 * <pre>{@code
 * AitherRuntime runtime = AitherRuntime.builder()
 *     .chatProvider(FakeProvider.chat(List.of(
 *         FakeProvider.toolCall("get_time", Map.of("zone", "UTC")),
 *         FakeProvider.respond("the time is 12:00 UTC"))))
 *     .tool(getTimeTool)
 *     .build()
 *     .start();
 * }</pre>
 */
public final class FakeProvider {
    private FakeProvider() {}

    /** Returns a chat configuration answering from the scripted steps. */
    public static ChatProviderConfig chat(List<Map<String, Object>> script) {
        return chat(script, null);
    }

    /** Returns a chat configuration answering from the scripted steps. */
    public static ChatProviderConfig chat(
            List<Map<String, Object>> script, String model) {
        Objects.requireNonNull(script, "script");
        if (script.isEmpty()) {
            throw new IllegalArgumentException(
                "script must contain at least one step");
        }
        ChatProviderConfig.Builder builder = ChatProviderConfig.builder("fake")
            .option("script", List.copyOf(script));
        if (model != null) {
            builder.model(model);
        }
        return builder.build();
    }

    /**
     * Returns a chat configuration replaying a recorded conversation
     * fixture byte-identically, verifying each request against the
     * recorded messages.
     */
    public static ChatProviderConfig replay(Path fixture) {
        return replay(fixture, true);
    }

    /** Returns a chat configuration replaying a recorded fixture. */
    public static ChatProviderConfig replay(Path fixture, boolean verifyRequests) {
        Objects.requireNonNull(fixture, "fixture");
        return ChatProviderConfig.builder("fake")
            .option("replay_path", fixture.toString())
            .option("verify_requests", verifyRequests)
            .build();
    }

    /**
     * Returns a copy of a chat configuration that records every exchange
     * to a fixture file for later replay. Secrets are redacted on record.
     */
    public static ChatProviderConfig record(
            ChatProviderConfig configuration, Path fixture) {
        Objects.requireNonNull(configuration, "configuration");
        Objects.requireNonNull(fixture, "fixture");
        ChatProviderConfig.Builder builder =
            ChatProviderConfig.builder(configuration.provider());
        configuration.options().forEach(builder::option);
        return builder
            .option("record", Map.of("path", fixture.toString()))
            .build();
    }

    /** A step answering with the given assistant content. */
    public static Map<String, Object> respond(String content) {
        Objects.requireNonNull(content, "content");
        return Map.of("content", content);
    }

    /** A step answering with streaming deltas that join to the content. */
    public static Map<String, Object> stream(String... deltas) {
        Objects.requireNonNull(deltas, "deltas");
        if (deltas.length == 0) {
            throw new IllegalArgumentException(
                "stream requires at least one delta");
        }
        return Map.of(
            "deltas", List.of(deltas),
            "content", String.join("", deltas));
    }

    /** A step answering with reasoning before the assistant content. */
    public static Map<String, Object> respondWithReasoning(
            String reasoning, String content) {
        Objects.requireNonNull(reasoning, "reasoning");
        Objects.requireNonNull(content, "content");
        return Map.of("reasoning", reasoning, "content", content);
    }

    /** A step streaming reasoning deltas before the content deltas. */
    public static Map<String, Object> streamWithReasoning(
            List<String> reasoningDeltas, String... deltas) {
        Objects.requireNonNull(reasoningDeltas, "reasoningDeltas");
        Objects.requireNonNull(deltas, "deltas");
        if (reasoningDeltas.isEmpty() || deltas.length == 0) {
            throw new IllegalArgumentException(
                "streamWithReasoning requires reasoning and content deltas");
        }
        return Map.of(
            "reasoning_deltas", List.copyOf(reasoningDeltas),
            "deltas", List.of(deltas),
            "content", String.join("", deltas));
    }

    /** A step asking the Runtime tool loop to execute one tool call. */
    public static Map<String, Object> toolCall(
            String name, Map<String, Object> arguments) {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(arguments, "arguments");
        return Map.of(
            "content", "",
            "tool_calls", List.of(Map.of(
                "name", name,
                "arguments", Map.copyOf(arguments))));
    }

    /**
     * A step failing the attempt. Retryable failures consume one step per
     * attempt under the shared retry policy, like the bundled providers.
     */
    public static Map<String, Object> error(
            String message, int status, boolean retryable) {
        Objects.requireNonNull(message, "message");
        Map<String, Object> error = new LinkedHashMap<>();
        error.put("message", message);
        error.put("kind", "upstream_http");
        error.put("status", status);
        error.put("retryable", retryable);
        return Map.of("error", Map.copyOf(error));
    }
}
