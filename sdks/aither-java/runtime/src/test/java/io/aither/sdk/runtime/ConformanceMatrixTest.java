package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.DynamicTest;
import org.junit.jupiter.api.TestFactory;

/**
 * Shared cross-SDK conformance matrix. The scenario definitions live in
 * tests/conformance/scenarios.json and the JavaScript runner executes the
 * same file against the deterministic fake provider. A divergence between
 * SDKs fails here or there, not in production.
 */
final class ConformanceMatrixTest {

    @TestFactory
    List<DynamicTest> conformanceScenarios() throws IOException {
        Map<String, Object> matrix = Json.parseObject(
            Files.readString(scenariosPath()));
        List<DynamicTest> tests = new ArrayList<>();
        for (Object entry : list(matrix.get("scenarios"))) {
            Map<String, Object> scenario = map(entry);
            Object exception = map(scenario.get("exceptions")).get("java");
            tests.add(DynamicTest.dynamicTest(
                "conformance: " + scenario.get("id")
                    + (exception == null ? "" : " (documented exception: " + exception + ")"),
                () -> {
                    if (exception == null) {
                        runScenario(scenario);
                    }
                }));
        }
        return tests;
    }

    private void runScenario(Map<String, Object> scenario) {
        List<String> calls = new CopyOnWriteArrayList<>();
        Map<String, Object> expect = map(scenario.get("expect"));
        AitherRuntimeBuilder builder = AitherRuntime.builder();
        if (scenario.get("script") != null) {
            builder.chatProvider(ChatProviderConfig.builder("fake")
                .option("script", scenario.get("script"))
                .build());
        }
        if ("embed".equals(scenario.get("kind"))) {
            builder.embeddingProvider(EmbeddingProviderConfig.builder("fake")
                .option("dimensions", scenario.get("dimensions"))
                .build());
        }
        for (Map.Entry<String, Object> named
                : map(scenario.get("chat_providers")).entrySet()) {
            Map<String, Object> namedConfig = map(named.getValue());
            builder.namedChatProvider(named.getKey(),
                ChatProviderConfig.builder("fake")
                    .model((String) namedConfig.get("model"))
                    .option("script", namedConfig.get("script"))
                    .build());
        }
        if (Boolean.TRUE.equals(scenario.get("aitherons_enabled"))) {
            builder.enableAitherons();
        }
        if (scenario.get("session_store") != null) {
            builder.sessionStore((String) scenario.get("session_store"), Map.of());
        }
        if (scenario.get("max_tool_steps") instanceof Number maxToolSteps) {
            builder.maxToolSteps(maxToolSteps.intValue());
        }
        if (scenario.get("max_tool_result_bytes") instanceof Number maxBytes) {
            builder.maxToolResultBytes(maxBytes.intValue());
        }
        for (Object entry : list(scenario.get("tools"))) {
            builder.tool(hostTool(map(entry), calls));
        }
        if (expect.get("create_error_contains") != null) {
            RuntimeException error = assertThrows(RuntimeException.class,
                () -> builder.build().start().close());
            assertTrue(String.valueOf(error.getMessage())
                .contains((String) expect.get("create_error_contains")),
                () -> "unexpected error: " + error.getMessage());
            return;
        }
        try (AitherRuntime runtime = builder.build().start()) {
            if (expect.get("error_contains") != null) {
                RuntimeException error = assertThrows(RuntimeException.class,
                    () -> runtime.chat(messages(scenario), options(scenario)));
                assertTrue(String.valueOf(error.getMessage())
                    .contains((String) expect.get("error_contains")),
                    () -> "unexpected error: " + error.getMessage());
                assertTrue(!String.valueOf(error.getMessage())
                    .contains(".lua:"),
                    () -> "error leaks Lua path: " + error.getMessage());
                if (expect.get("error_code") != null) {
                    assertTrue(String.valueOf(error.getMessage())
                        .contains((String) expect.get("error_code") + ":"),
                        () -> "error lacks stable code: "
                            + error.getMessage());
                }
                if (expect.get("tool_calls") != null) {
                    assertEquals(expect.get("tool_calls"), calls);
                }
                return;
            }
            switch ((String) scenario.get("kind")) {
                case "chat" -> {
                    ChatResponse response = runtime.chat(
                        messages(scenario), options(scenario));
                    check(expect, response, null, calls);
                }
                case "stream" -> {
                    List<String> deltas = new ArrayList<>();
                    ChatResponse completed = null;
                    try (ChatStream stream = runtime.chatStream(messages(scenario))) {
                        while (stream.hasNext()) {
                            ChatStreamEvent event = stream.next();
                            if (event.type().equals("delta")) {
                                deltas.add(event.content());
                            } else {
                                completed = event.response();
                            }
                        }
                    }
                    check(expect, completed, deltas, calls);
                }
                case "embed" -> {
                    Embedding embedding = runtime.embed((String) scenario.get("input"));
                    assertEquals(
                        ((Number) expect.get("dimensions")).intValue(),
                        embedding.dimensions());
                    assertEquals(expect.get("model"), embedding.model());
                    Embedding again = runtime.embed((String) scenario.get("input"));
                    assertEquals(embedding.vector(), again.vector());
                }
                case "cancel" -> {
                    boolean cancelled = false;
                    int seen = 0;
                    try (ChatStream stream = runtime.chatStream(messages(scenario))) {
                        while (stream.hasNext()) {
                            ChatStreamEvent event = stream.next();
                            if (event.type().equals("delta")) {
                                seen++;
                                if (seen >= ((Number) scenario
                                        .get("cancel_after_deltas")).intValue()) {
                                    stream.close();
                                    cancelled = true;
                                    break;
                                }
                            }
                        }
                    } catch (RuntimeException error) {
                        cancelled = true;
                    }
                    assertEquals(expect.get("cancelled"), cancelled);
                }
                case "lifecycle" -> {
                    ChatResponse response = runtime.chat(messages(scenario));
                    check(expect, response, null, calls);
                    runtime.close();
                    assertThrows(RuntimeException.class,
                        () -> runtime.chat(messages(scenario)));
                }
                case "agent" -> runAgentScenario(scenario, runtime, expect, calls);
                case "aitheron" -> {
                    ChatResponse response = null;
                    Aitheron aitheron = runtime.createAitheron(
                        aitheronConfig(scenario));
                    try {
                        List<Object> turns = list(scenario.get("turns"));
                        for (int index = 0; index < turns.size(); index++) {
                            if (index > 0 && Boolean.TRUE.equals(
                                    scenario.get("recreate_aitheron"))) {
                                // Destroying and recreating the resident
                                // Aitheron with the same session id proves
                                // the history comes from the SessionStore,
                                // not from resident memory.
                                aitheron.close();
                                aitheron = runtime.createAitheron(
                                    aitheronConfig(scenario));
                            }
                            response = aitheron.chat(
                                ChatMessage.user((String) turns.get(index)));
                        }
                    } finally {
                        aitheron.close();
                    }
                    check(expect, response, null, calls);
                }
                default -> fail("unknown scenario kind " + scenario.get("kind"));
            }
        }
    }

    private void runAgentScenario(
            Map<String, Object> scenario,
            AitherRuntime runtime,
            Map<String, Object> expect,
            List<String> calls) {
        Map<String, Object> agent = map(scenario.get("agent"));
        List<String> finishedTools = new CopyOnWriteArrayList<>();
        AgentRunOptions.Builder options = AgentRunOptions.builder()
            .onEvent(event -> {
                if (event.type().equals("tool_call_finished")) {
                    finishedTools.add(event.name());
                }
            });
        if (agent.get("max_steps") != null) {
            options.maxSteps(((Number) agent.get("max_steps")).intValue());
        }
        if (agent.get("max_tool_calls") != null) {
            options.maxToolCalls(
                ((Number) agent.get("max_tool_calls")).intValue());
        }
        if (agent.get("max_total_tokens") != null) {
            options.maxTotalTokens(
                ((Number) agent.get("max_total_tokens")).longValue());
        }
        if (agent.get("max_duration_ms") != null) {
            options.maxDurationMillis(
                ((Number) agent.get("max_duration_ms")).longValue());
        }
        if (agent.get("tool_retries") != null) {
            Map<String, Integer> retries = new LinkedHashMap<>();
            map(agent.get("tool_retries")).forEach((name, count) ->
                retries.put(name, ((Number) count).intValue()));
            options.toolRetries(retries);
        }
        if (agent.get("approval_tools") != null) {
            List<String> approvalTools = new ArrayList<>();
            for (Object name : list(agent.get("approval_tools"))) {
                approvalTools.add((String) name);
            }
            options.approvalTools(approvalTools);
            if (agent.get("approval_timeout_ms") != null) {
                options.approvalTimeoutMillis(
                    ((Number) agent.get("approval_timeout_ms")).longValue());
            }
            options.approvalHandler(request -> {
                if (agent.get("approval_delay_ms") != null) {
                    try {
                        Thread.sleep(
                            ((Number) agent.get("approval_delay_ms")).longValue());
                    } catch (InterruptedException interrupted) {
                        Thread.currentThread().interrupt();
                    }
                }
                return "deny".equals(agent.get("approval"))
                    ? AgentApprovalDecision.deny("denied by scenario")
                    : AgentApprovalDecision.approve();
            });
        }

        AgentRunResult result;
        String content;
        if (Boolean.TRUE.equals(scenario.get("aitherons_enabled"))) {
            Aitheron aitheron = runtime.createAitheron(aitheronConfig(scenario));
            try {
                result = aitheron.run(
                    ChatMessage.user((String) list(scenario.get("turns")).get(0)),
                    options.build());
                content = result.response() == null
                    ? null : (String) result.response().message().content();
                if (scenario.get("followup") != null) {
                    content = (String) aitheron.chat(ChatMessage.user(
                        (String) scenario.get("followup"))).message().content();
                }
            } finally {
                aitheron.close();
            }
        } else {
            result = runtime.runAgent(messages(scenario), options.build());
            content = result.response() == null
                ? null : (String) result.response().message().content();
        }

        if (expect.get("content") != null) {
            assertEquals(expect.get("content"), content);
        }
        if (expect.get("stop_reason") != null) {
            assertEquals(expect.get("stop_reason"), result.stopReason().wireName());
        }
        if (expect.get("steps") != null) {
            assertEquals(
                ((Number) expect.get("steps")).intValue(), result.steps());
        }
        if (expect.get("tool_call_count") != null) {
            assertEquals(
                ((Number) expect.get("tool_call_count")).intValue(),
                result.toolCalls());
        }
        if (expect.get("error_code") != null) {
            assertEquals(expect.get("error_code"), result.error().code());
        }
        if (expect.get("finished_tools") != null) {
            assertEquals(expect.get("finished_tools"), finishedTools);
        }
        if (expect.get("tool_calls") != null) {
            List<String> actual = new ArrayList<>(calls);
            List<Object> expected = new ArrayList<>(list(expect.get("tool_calls")));
            if (Boolean.TRUE.equals(scenario.get("parallel"))) {
                actual.sort(null);
                expected.sort(null);
            }
            assertEquals(expected, actual);
        }
    }

    @SuppressWarnings("unchecked")
    private AitherTool hostTool(Map<String, Object> tool, List<String> calls) {
        AitherTool.Builder builder = AitherTool.builder((String) tool.get("name"))
            .description("Conformance tool " + tool.get("name"))
            .inputSchema(tool.get("input_schema") == null
                ? Map.of("type", "object")
                : (Map<String, Object>) tool.get("input_schema"));
        if (tool.get("timeout_ms") != null) {
            builder.timeoutMillis(((Number) tool.get("timeout_ms")).longValue());
        }
        AtomicInteger failuresLeft = new AtomicInteger(
            tool.get("fail_times") == null
                ? 0 : ((Number) tool.get("fail_times")).intValue());
        return builder.handler(arguments -> {
            calls.add((String) tool.get("name"));
            if ("failure".equals(tool.get("behavior"))
                || ("fail_then_result".equals(tool.get("behavior"))
                    && failuresLeft.getAndDecrement() > 0)) {
                throw new AitherTool.Failure(
                    (String) tool.get("code"), (String) tool.get("message"));
            }
            if ("sleep".equals(tool.get("behavior"))) {
                try {
                    Thread.sleep(((Number) tool.get("sleep_ms")).longValue());
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                }
            }
            if ("invalid_result".equals(tool.get("behavior"))) {
                return new Object();
            }
            if ("result_repeat".equals(tool.get("behavior"))) {
                return "a".repeat(((Number) tool.get("repeat_count")).intValue())
                    + (tool.get("repeat_suffix") == null
                        ? "" : (String) tool.get("repeat_suffix"));
            }
            return tool.get("result");
        }).build();
    }

    private void check(
            Map<String, Object> expect,
            ChatResponse response,
            List<String> deltas,
            List<String> calls) {
        if (expect.get("content") != null) {
            assertEquals(expect.get("content"), response.message().content());
        }
        if (expect.get("finish_reason") != null) {
            assertEquals(expect.get("finish_reason"), response.finishReason());
        }
        if (expect.get("model") != null) {
            assertEquals(expect.get("model"), response.model());
        }
        if (expect.get("deltas") != null) {
            assertEquals(expect.get("deltas"), deltas);
        }
        if (expect.get("tool_calls") != null) {
            assertEquals(expect.get("tool_calls"), calls);
        }
        if (expect.get("parsed") != null) {
            assertEquals(normalize(expect.get("parsed")), normalize(response.parsed()));
        }
        if (expect.get("prompt_tokens") != null) {
            assertEquals(
                ((Number) expect.get("prompt_tokens")).longValue(),
                response.usage().promptTokens()
            );
        }
    }

    /** Numbers cross the shim as longs or doubles; compare by value. */
    private Object normalize(Object value) {
        if (value instanceof Number number) {
            return number.doubleValue();
        }
        if (value instanceof Map<?, ?> map) {
            Map<String, Object> normalized = new LinkedHashMap<>();
            map.forEach((key, entry) ->
                normalized.put(String.valueOf(key), normalize(entry)));
            return normalized;
        }
        if (value instanceof List<?> list) {
            return list.stream().map(this::normalize).toList();
        }
        return value;
    }

    private AitheronConfig aitheronConfig(Map<String, Object> scenario) {
        Map<String, Object> config = map(scenario.get("aitheron"));
        AitheronConfig.Builder builder = AitheronConfig.builder()
            .name("conformance")
            .instructions(config.get("instructions") instanceof String instructions
                ? instructions
                : "Answer briefly.");
        if (config.get("context_budget") instanceof Number budget) {
            builder.contextBudget(budget.intValue());
        }
        Object tokenCounter = config.get("token_counter");
        if (tokenCounter instanceof String name) {
            builder.tokenCounter(TokenCounter.named(name));
        } else if (tokenCounter instanceof Map<?, ?> ratio
            && ratio.get("bytes_per_token") instanceof Number bytesPerToken) {
            builder.tokenCounter(
                TokenCounter.bytesPerToken(bytesPerToken.doubleValue()));
        }
        if (scenario.get("session_id") != null) {
            builder.sessionId((String) scenario.get("session_id"));
        }
        if (scenario.get("aitheron_provider") != null) {
            builder.provider((String) scenario.get("aitheron_provider"));
        }
        if (scenario.get("aitheron_tools") != null) {
            List<String> tools = new ArrayList<>();
            for (Object name : list(scenario.get("aitheron_tools"))) {
                tools.add((String) name);
            }
            builder.tools(tools);
        }
        return builder.build();
    }

    private List<ChatMessage> messages(Map<String, Object> scenario) {
        List<ChatMessage> messages = new ArrayList<>();
        for (Object entry : list(scenario.get("messages"))) {
            Map<String, Object> message = map(entry);
            messages.add(new ChatMessage(
                (String) message.get("role"), (String) message.get("content")));
        }
        return messages;
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> options(Map<String, Object> scenario) {
        Object options = scenario.get("options");
        return options == null ? Map.of() : (Map<String, Object>) options;
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> map(Object value) {
        return value == null ? Map.of() : (Map<String, Object>) value;
    }

    @SuppressWarnings("unchecked")
    private static List<Object> list(Object value) {
        return value == null ? List.of() : (List<Object>) value;
    }

    private static Path scenariosPath() {
        Path directory = Path.of("").toAbsolutePath();
        while (directory != null) {
            Path candidate = directory.resolve(
                Path.of("tests", "conformance", "scenarios.json"));
            if (Files.isRegularFile(candidate)) {
                return candidate;
            }
            directory = directory.getParent();
        }
        throw new IllegalStateException("Could not locate conformance scenarios");
    }

    /** Minimal JSON reader for the controlled scenario file format. */
    private static final class Json {
        private final String text;
        private int position;

        private Json(String text) {
            this.text = text;
        }

        static Map<String, Object> parseObject(String text) {
            Json json = new Json(text);
            Object value = json.value();
            json.skipWhitespace();
            if (json.position != text.length()) {
                throw new IllegalArgumentException("Trailing JSON content");
            }
            return map(value);
        }

        private Object value() {
            skipWhitespace();
            char next = text.charAt(position);
            return switch (next) {
                case '{' -> object();
                case '[' -> array();
                case '"' -> string();
                case 't' -> literal("true", Boolean.TRUE);
                case 'f' -> literal("false", Boolean.FALSE);
                case 'n' -> literal("null", null);
                default -> number();
            };
        }

        private Map<String, Object> object() {
            Map<String, Object> object = new LinkedHashMap<>();
            position++;
            skipWhitespace();
            if (text.charAt(position) == '}') {
                position++;
                return object;
            }
            while (true) {
                skipWhitespace();
                String key = string();
                skipWhitespace();
                expect(':');
                object.put(key, value());
                skipWhitespace();
                if (text.charAt(position++) == '}') {
                    return object;
                }
            }
        }

        private List<Object> array() {
            List<Object> array = new ArrayList<>();
            position++;
            skipWhitespace();
            if (text.charAt(position) == ']') {
                position++;
                return array;
            }
            while (true) {
                array.add(value());
                skipWhitespace();
                if (text.charAt(position++) == ']') {
                    return array;
                }
            }
        }

        private String string() {
            StringBuilder builder = new StringBuilder();
            position++;
            while (true) {
                char next = text.charAt(position++);
                if (next == '"') {
                    return builder.toString();
                }
                if (next != '\\') {
                    builder.append(next);
                    continue;
                }
                char escape = text.charAt(position++);
                switch (escape) {
                    case 'n' -> builder.append('\n');
                    case 't' -> builder.append('\t');
                    case 'r' -> builder.append('\r');
                    case 'b' -> builder.append('\b');
                    case 'f' -> builder.append('\f');
                    case 'u' -> {
                        builder.append((char) Integer.parseInt(
                            text.substring(position, position + 4), 16));
                        position += 4;
                    }
                    default -> builder.append(escape);
                }
            }
        }

        private Object literal(String literal, Object value) {
            if (!text.startsWith(literal, position)) {
                throw new IllegalArgumentException("Invalid JSON literal");
            }
            position += literal.length();
            return value;
        }

        private Number number() {
            int start = position;
            while (position < text.length()
                    && "-+0123456789.eE".indexOf(text.charAt(position)) >= 0) {
                position++;
            }
            String token = text.substring(start, position);
            return token.contains(".") || token.contains("e") || token.contains("E")
                ? Double.parseDouble(token)
                : Long.parseLong(token);
        }

        private void expect(char expected) {
            if (text.charAt(position++) != expected) {
                throw new IllegalArgumentException("Expected " + expected);
            }
        }

        private void skipWhitespace() {
            while (position < text.length()
                    && Character.isWhitespace(text.charAt(position))) {
                position++;
            }
        }
    }
}
