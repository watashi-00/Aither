package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.embedding.EmbeddingProviderConfig;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.retrieval.VectorStoreConfig;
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
        if (scenario.get("embedding_dimensions") != null) {
            builder.embeddingProvider(EmbeddingProviderConfig.builder("fake")
                .option("dimensions", scenario.get("embedding_dimensions"))
                .build());
        }
        if (scenario.get("vector_store") != null) {
            builder.vectorStore(VectorStoreConfig.builder(
                (String) scenario.get("vector_store")).build());
        }
        if (scenario.get("max_resident_aitherons") instanceof Number maxResident) {
            builder.maxResidentAitherons(maxResident.intValue());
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
            builder.sessionStore(SessionStoreConfig.builder(
                (String) scenario.get("session_store")).build());
        }
        if (scenario.get("session_store_config") != null) {
            Map<String, Object> storeConfig =
                map(scenario.get("session_store_config"));
            SessionStoreConfig.Builder storeBuilder =
                SessionStoreConfig.builder(
                    (String) storeConfig.get("provider"));
            for (Map.Entry<String, Object> option
                    : storeConfig.entrySet()) {
                if (!"provider".equals(option.getKey())) {
                    storeBuilder.option(
                        option.getKey(), option.getValue());
                }
            }
            builder.sessionStore(storeBuilder.build());
        }
        if (scenario.get("max_tool_steps") instanceof Number maxToolSteps) {
            builder.maxToolSteps(maxToolSteps.intValue());
        }
        if (scenario.get("max_tool_result_bytes") instanceof Number maxBytes) {
            builder.maxToolResultBytes(maxBytes.intValue());
        }
        Object runtimeTokenCounter = scenario.get("runtime_token_counter");
        if (runtimeTokenCounter instanceof String name) {
            builder.tokenCounter(TokenCounter.named(name));
        } else if (runtimeTokenCounter instanceof Map<?, ?> ratio
                && ratio.get("bytes_per_token") instanceof Number bytesPerToken) {
            builder.tokenCounter(
                TokenCounter.bytesPerToken(bytesPerToken.doubleValue()));
        }
        for (Object entry : list(scenario.get("tools"))) {
            builder.tool(hostTool(map(entry), calls));
        }
        if (scenario.get("observability") != null) {
            Map<String, Object> observability =
                map(scenario.get("observability"));
            ObservabilityConfig.Builder observabilityBuilder =
                ObservabilityConfig.builder();
            if (observability.get("prices") != null) {
                Map<String, Object> prices = map(observability.get("prices"));
                List<ObservabilityConfig.ModelPrice> models =
                    new ArrayList<>();
                for (Object entry : list(prices.get("models"))) {
                    Map<String, Object> model = map(entry);
                    models.add(new ObservabilityConfig.ModelPrice(
                        (String) model.get("provider"),
                        (String) model.get("model"),
                        ((Number) model.get("prompt_per_million"))
                            .doubleValue(),
                        ((Number) model.get("completion_per_million"))
                            .doubleValue()));
                }
                observabilityBuilder.prices(
                    (String) prices.get("currency"), models);
            }
            builder.observability(observabilityBuilder.build());
        }
        if (expect.get("create_error_contains") != null) {
            RuntimeException error = assertThrows(RuntimeException.class,
                () -> builder.build().start().close());
            assertTrue(String.valueOf(error.getMessage())
                .contains((String) expect.get("create_error_contains")),
                () -> "unexpected error: " + error.getMessage());
            assertNoDuplicatedErrorPrefix(error.getMessage());
            return;
        }
        try (AitherRuntime runtime = builder.build().start()) {
            if (expect.get("error_contains") != null
                    || (expect.get("typed_error") != null
                        && "chat".equals(scenario.get("kind")))) {
                AitherException error = assertThrows(AitherException.class,
                    () -> runtime.chat(messages(scenario), options(scenario)));
                if (expect.get("error_contains") != null) {
                    assertTrue(String.valueOf(error.getMessage())
                            .contains((String) expect.get("error_contains"))
                        || error.rawCode()
                            .equals(expect.get("error_contains")),
                        () -> "unexpected error: " + error.rawCode()
                            + ": " + error.getMessage());
                }
                assertTypedError(expect, error.code().wireName(),
                    error.category().name().toLowerCase(),
                    error.retryable(), error.getMessage());
                assertTrue(!String.valueOf(error.getMessage())
                    .contains(".lua:"),
                    () -> "error leaks Lua path: " + error.getMessage());
                assertNoDuplicatedErrorPrefix(error.getMessage());
                if (expect.get("error_code") != null) {
                    assertEquals(expect.get("error_code"), error.rawCode(),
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
                    List<String> reasoningDeltas = new ArrayList<>();
                    ChatResponse completed = null;
                    try (ChatStream stream = runtime.chatStream(messages(scenario))) {
                        while (stream.hasNext()) {
                            ChatStreamEvent event = stream.next();
                            if (event.type() == ChatStreamEvent.Type.DELTA) {
                                deltas.add(event.content());
                            } else if (event.type() == ChatStreamEvent.Type.REASONING_DELTA) {
                                reasoningDeltas.add(event.content());
                            } else {
                                completed = event.response();
                            }
                        }
                    }
                    check(expect, completed, deltas, calls);
                    if (expect.get("reasoning_deltas") != null) {
                        assertEquals(
                            expect.get("reasoning_deltas"), reasoningDeltas);
                    }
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
                            if (event.type() == ChatStreamEvent.Type.DELTA) {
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
                case "observability" ->
                    runObservabilityScenario(scenario, runtime, expect);
                case "aitheron" -> {
                    if (expect.get("typed_error") != null) {
                        AitherException error = assertThrows(
                            AitherException.class, () -> {
                                Aitheron resident = runtime.createAitheron(
                                    aitheronConfig(scenario));
                                try {
                                    resident.chat(ChatMessage.user(
                                        (String) list(
                                            scenario.get("turns")).get(0)));
                                } finally {
                                    resident.close();
                                }
                            });
                        assertTypedError(expect,
                            error.code().wireName(),
                            error.category().name().toLowerCase(),
                            error.retryable(), error.getMessage());
                        return;
                    }
                    ChatResponse response = null;
                    List<String> rememberIds = new ArrayList<>();
                    Aitheron aitheron = runtime.createAitheron(
                        aitheronConfig(scenario));
                    Aitheron peer = null;
                    try {
                        if (scenario.get("remember") != null
                                && scenario.get("remember_after_turn") == null) {
                            rememberIds.addAll(
                                rememberFacts(aitheron, scenario));
                        }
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
                            ChatMessage turnMessage =
                                turnMessage(turns.get(index));
                            if (Boolean.TRUE.equals(
                                    scenario.get("stream_turns"))) {
                                try (ChatStream stream = aitheron.chatStream(
                                        turnMessage)) {
                                    while (stream.hasNext()) {
                                        ChatStreamEvent event = stream.next();
                                        if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                                            response = event.response();
                                        }
                                    }
                                }
                            } else {
                                response = aitheron.chat(turnMessage);
                            }
                            if (scenario.get("remember_after_turn")
                                    instanceof Number afterTurn
                                    && afterTurn.intValue() == index + 1) {
                                rememberIds.addAll(
                                    rememberFacts(aitheron, scenario));
                            }
                        }
                        Map<String, Object> snapshot = null;
                        if (expect.get("context_snapshot") != null
                                || expect.get("context_event_types") != null) {
                            snapshot = aitheron.contextUsageSnapshot();
                        }
                        String peerContent = null;
                        Map<String, Object> peerSnapshot = null;
                        if (scenario.get("peer_aitheron") != null) {
                            // A second resident Aitheron with its own
                            // session id proves memory stays inside its
                            // namespace.
                            Map<String, Object> peerConfig =
                                map(scenario.get("peer_aitheron"));
                            peer = runtime.createAitheron(aitheronConfig(
                                scenario,
                                (String) peerConfig.get("name"),
                                (String) peerConfig.get("session_id")));
                            ChatResponse peerResponse = null;
                            for (Object turn : list(peerConfig.get("turns"))) {
                                peerResponse = peer.chat(
                                    ChatMessage.user((String) turn));
                            }
                            peerContent =
                                (String) peerResponse.message().content();
                            if (expect.get("peer_context_snapshot") != null
                                    || expect.get(
                                        "peer_context_event_types") != null) {
                                peerSnapshot = peer.contextUsageSnapshot();
                            }
                        }
                        check(expect, response, null, calls);
                        if (expect.get("remember_id_prefix") != null) {
                            assertTrue(!rememberIds.isEmpty(),
                                "scenario should remember at least one fact");
                            for (String documentId : rememberIds) {
                                assertTrue(documentId.startsWith(
                                    (String) expect.get("remember_id_prefix")),
                                    () -> "unexpected document id: "
                                        + documentId);
                            }
                        }
                        checkSnapshot(expect, snapshot,
                            "context_snapshot", "context_event_types");
                        if (expect.get("peer_content") != null) {
                            assertEquals(
                                expect.get("peer_content"), peerContent);
                        }
                        checkSnapshot(expect, peerSnapshot,
                            "peer_context_snapshot",
                            "peer_context_event_types");
                    } finally {
                        if (peer != null) {
                            peer.close();
                        }
                        aitheron.close();
                    }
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
                if (event.type() == AgentEvent.Type.TOOL_CALL_FINISHED) {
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
                if (Boolean.TRUE.equals(agent.get("approval_never_resolves"))) {
                    // Never resolves within the test: the approval
                    // timeout is the only possible outcome, however
                    // loaded the runner is, so no timer race decides
                    // the result. The SDK cancels this handler when
                    // the timeout fires, interrupting the sleep.
                    try {
                        Thread.sleep(60_000);
                    } catch (InterruptedException interrupted) {
                        Thread.currentThread().interrupt();
                    }
                }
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
            assertEquals(expect.get("error_code"), result.error().rawCode());
        }
        if (expect.get("typed_error") != null) {
            assertTrue(result.error() != null,
                "agent run should carry a typed error");
            assertTypedError(expect, result.error().code().wireName(),
                result.error().code().category().name().toLowerCase(),
                result.error().code().retryable(),
                result.error().message());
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


    private void runObservabilityScenario(
            Map<String, Object> scenario,
            AitherRuntime runtime,
            Map<String, Object> expect) {
        boolean callback = "callback".equals(scenario.get("collect"));
        List<ObservabilityEvent> received = new CopyOnWriteArrayList<>();
        if (callback) {
            runtime.onEvent(received::add);
        }
        Aitheron aitheron = runtime.createAitheron(aitheronConfig(scenario));
        try {
            for (Object fact : list(scenario.get("remember"))) {
                aitheron.remember((String) fact);
            }
            // The remember write has its own trace; the assertions below
            // cover the agent run trace only.
            if (callback) {
                received.clear();
            } else {
                runtime.pollObservabilityEvents();
            }
            AgentRunResult result = aitheron.run(
                ChatMessage.user((String) scenario.get("message")),
                AgentRunOptions.builder().maxSteps(4).build());
            assertEquals(expect.get("content"),
                result.response().message().content());
            List<ObservabilityEvent> events = callback
                ? new ArrayList<>(received)
                : runtime.pollObservabilityEvents().events();
            List<String> types = new ArrayList<>();
            for (ObservabilityEvent event : events) {
                types.add(event.type());
            }
            assertEquals(expect.get("event_types"), types);
            String traceId = events.get(0).traceId();
            Long aitheronId = events.get(0).aitheronId();
            for (ObservabilityEvent event : events) {
                assertEquals(traceId, event.traceId());
                assertEquals(aitheronId, event.aitheronId());
            }
            assertTrue(aitheronId != null, "events carry the aitheron id");
            List<ObservabilityEvent> providers = events.stream()
                .filter(event -> event.type().equals("provider")).toList();
            List<ObservabilityEvent> steps = events.stream()
                .filter(event -> event.type().equals("agent_step")).toList();
            ObservabilityEvent embedding = events.stream()
                .filter(event -> event.type().equals("embedding"))
                .findFirst().orElseThrow();
            ObservabilityEvent retrieval = events.stream()
                .filter(event -> event.type().equals("retrieval"))
                .findFirst().orElseThrow();
            ObservabilityEvent tool = events.stream()
                .filter(event -> event.type().equals("tool"))
                .findFirst().orElseThrow();
            ObservabilityEvent run = events.stream()
                .filter(event -> event.type().equals("agent_run"))
                .findFirst().orElseThrow();
            assertEquals(retrieval.spanId(), embedding.parentSpanId());
            assertEquals(steps.get(0).spanId(),
                providers.get(0).parentSpanId());
            assertEquals(steps.get(0).spanId(), tool.parentSpanId());
            assertEquals(run.spanId(), steps.get(0).parentSpanId());
            assertEquals("fake", providers.get(0).provider());
            assertEquals("fake-model", providers.get(0).model());
            assertEquals(
                ((Number) expect.get("total_tokens")).longValue(),
                run.usage().totalTokens().longValue());
            String serialized = events.toString();
            for (Object marker : list(expect.get("redacted"))) {
                assertFalse(serialized.contains((String) marker),
                    "event payload leaked " + marker);
            }
            Map<String, Object> snapshot = runtime.usageSnapshot();
            Map<?, ?> totals = (Map<?, ?>) snapshot.get("totals");
            assertEquals(
                ((Number) expect.get("total_tokens")).longValue(),
                ((Number) totals.get("total_tokens")).longValue());
            assertEquals(
                ((Number) expect.get("provider_calls")).longValue(),
                ((Number) totals.get("provider_calls")).longValue());
            assertEquals(
                ((Number) expect.get("tool_calls")).longValue(),
                ((Number) totals.get("tool_calls")).longValue());
            if (expect.get("cost_amount") == null) {
                assertFalse(totals.containsKey("cost"),
                    "cost must be absent without a price table");
                for (ObservabilityEvent provider : providers) {
                    assertNull(provider.cost());
                }
            } else {
                Map<?, ?> cost = (Map<?, ?>) totals.get("cost");
                assertEquals(
                    ((Number) expect.get("cost_amount")).doubleValue(),
                    ((Number) cost.get("amount")).doubleValue());
                assertEquals(expect.get("cost_currency"),
                    cost.get("currency"));
                assertEquals(
                    ((Number) expect.get("cost_amount")).doubleValue() / 2,
                    providers.get(0).cost().amount());
            }
            List<?> byAitheron = (List<?>) snapshot.get("by_aitheron");
            assertEquals(1, byAitheron.size());
            Map<?, ?> aitheronTotals = (Map<?, ?>) byAitheron.get(0);
            assertEquals(
                ((Number) expect.get("total_tokens")).longValue(),
                ((Number) aitheronTotals.get("total_tokens")).longValue());
        } finally {
            aitheron.close();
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
        if (expect.get("content_parts") != null) {
            assertEquals(
                normalize(expect.get("content_parts")),
                normalize(response.message().content()));
        }
        if (expect.get("text_content") != null) {
            assertEquals(
                expect.get("text_content"),
                response.message().textContent());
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

    private List<String> rememberFacts(
            Aitheron aitheron, Map<String, Object> scenario) {
        List<String> documentIds = new ArrayList<>();
        for (Object fact : list(scenario.get("remember"))) {
            documentIds.add(aitheron.remember((String) fact));
        }
        return documentIds;
    }

    private void checkSnapshot(
            Map<String, Object> expect,
            Map<String, Object> snapshot,
            String snapshotKey,
            String eventTypesKey) {
        if (expect.get(snapshotKey) != null) {
            assertSnapshotSubset(
                map(expect.get(snapshotKey)), snapshot, snapshotKey);
        }
        if (expect.get(eventTypesKey) != null) {
            List<Object> types = new ArrayList<>();
            for (Object event : list(snapshot.get("context_events"))) {
                types.add(map(event).get("type"));
            }
            assertEquals(list(expect.get(eventTypesKey)), types);
        }
    }

    // The snapshot carries more fields than a scenario pins down; every
    // declared field must match exactly, nested objects included.
    private void assertSnapshotSubset(
            Map<String, Object> expected,
            Map<String, Object> actual,
            String path) {
        for (Map.Entry<String, Object> entry : expected.entrySet()) {
            Object value = entry.getValue();
            Object actualValue = actual == null ? null : actual.get(entry.getKey());
            if (value instanceof Map<?, ?>) {
                assertTrue(actualValue instanceof Map<?, ?>,
                    () -> path + "." + entry.getKey()
                        + " should be an object");
                assertSnapshotSubset(
                    map(value), map(actualValue), path + "." + entry.getKey());
            } else {
                assertEquals(normalize(value), normalize(actualValue),
                    path + "." + entry.getKey());
            }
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
        return aitheronConfig(
            scenario, "conformance", (String) scenario.get("session_id"));
    }

    private AitheronConfig aitheronConfig(
            Map<String, Object> scenario, String aitheronName, String sessionId) {
        Map<String, Object> config = map(scenario.get("aitheron"));
        AitheronConfig.Builder builder = AitheronConfig.builder()
            .name(aitheronName)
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
        if (config.get("compaction") != null) {
            Map<String, Object> compaction = map(config.get("compaction"));
            AitheronCompactionConfig.Builder compactionBuilder =
                AitheronCompactionConfig.builder();
            if (compaction.get("enabled") instanceof Boolean enabled) {
                compactionBuilder.enabled(enabled);
            }
            if (compaction.get("summarization") instanceof String summarization) {
                compactionBuilder.summarization(
                    AitheronCompactionConfig.Summarization.fromWireName(
                        summarization));
            }
            if (compaction.get("keep_recent_turns") instanceof Number keep) {
                compactionBuilder.keepRecentTurns(keep.intValue());
            }
            builder.compaction(compactionBuilder.build());
        }
        if (config.get("memory") != null) {
            Map<String, Object> memory = map(config.get("memory"));
            AitheronMemoryConfig.Builder memoryBuilder =
                AitheronMemoryConfig.builder();
            if (memory.get("enabled") instanceof Boolean enabled) {
                memoryBuilder.enabled(enabled);
            }
            if (memory.get("write_policy") instanceof String writePolicy) {
                memoryBuilder.writePolicy(
                    AitheronMemoryConfig.WritePolicy.fromWireName(writePolicy));
            }
            if (memory.get("retrieve_limit") instanceof Number limit) {
                memoryBuilder.retrieveLimit(limit.intValue());
            }
            builder.memory(memoryBuilder.build());
        }
        if (sessionId != null) {
            builder.sessionId(sessionId);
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

    private ChatMessage turnMessage(Object turn) {
        if (turn instanceof String text) {
            return ChatMessage.user(text);
        }
        Map<String, Object> message = map(turn);
        return new ChatMessage(
            ChatMessage.Role.fromWireName((String) message.get("role")),
            message.get("content"));
    }

    private List<ChatMessage> messages(Map<String, Object> scenario) {
        List<ChatMessage> messages = new ArrayList<>();
        for (Object entry : list(scenario.get("messages"))) {
            Map<String, Object> message = map(entry);
            messages.add(new ChatMessage(
                ChatMessage.Role.fromWireName((String) message.get("role")),
            message.get("content")));
        }
        return messages;
    }

    @SuppressWarnings("unchecked")
    private ChatOptions options(Map<String, Object> scenario) {
        Object options = scenario.get("options");
        return options == null
            ? ChatOptions.builder().build()
            : ChatOptions.builder().options((Map<String, Object>) options).build();
    }

    // Typed error conformance (#357): the same failure carries the
    // same code, category, and retryable flag on both SDKs,
    // identified by the structured fields, never by message text,
    // and the message carries no internal path or boundary prefix.
    private static void assertTypedError(
            Map<String, Object> expect,
            String code,
            String category,
            boolean retryable,
            String message) {
        Map<String, Object> typed = map(expect.get("typed_error"));
        if (typed.isEmpty()) {
            return;
        }
        assertEquals(typed.get("code"), code, "typed error code");
        assertEquals(typed.get("category"), category,
            "typed error category");
        assertEquals(typed.get("retryable"), retryable,
            "typed error retryable");
        String text = String.valueOf(message);
        assertFalse(text.contains(".lua"),
            () -> "error leaks a Lua path: " + text);
        assertFalse(text.contains("src/aither"),
            () -> "error leaks an internal path: " + text);
        assertFalse(text.contains("Aither invoke failed"),
            () -> "error leaks the boundary prefix: " + text);
    }

    // The internal method name must appear at most once in an error
    // message, matching the JavaScript error surface.
    private static void assertNoDuplicatedErrorPrefix(String message) {
        assertFalse(String.valueOf(message)
                .matches("(?s).*\\b([a-z][a-z0-9_]*): \\1:.*"),
            () -> "error duplicates its prefix: " + message);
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
