import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  contentParts,
  createRuntime,
  fakeProvider,
  textContent
} from "@aither-runtime/sdk-js";

// Shared cross-SDK conformance matrix: the scenario definitions live in
// tests/conformance/scenarios.json and the Java runner executes the same
// file. A divergence between SDKs fails here or there, not in production.
const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const addonPath = path.join(repositoryRoot, "build", "native", "aither_napi.node");
const bundledAddonPath = path.join(
  packageRoot, "prebuilds", `${process.platform}-${process.arch}`, "aither_napi.node");
const hasNativeRuntime = existsSync(addonPath) || existsSync(bundledAddonPath);

const matrix = JSON.parse(readFileSync(
  path.join(repositoryRoot, "tests", "conformance", "scenarios.json"), "utf8"));

// The internal method name must appear at most once in an error
// message, matching the Java error surface.
function assertNoDuplicatedErrorPrefix(message) {
  assert.ok(!/\b([a-z][a-z0-9_]*): \1:/.test(String(message)),
    `error duplicates its prefix: ${message}`);
}

// Typed error conformance (#357): the same failure carries the same
// code, category, and retryable flag on both SDKs, identified by
// the structured fields, never by message text, and the message
// carries no internal path or boundary prefix.
function assertTypedError(error, scenario) {
  const typed = scenario.expect.typed_error;
  if (typed === undefined) return;
  assert.equal(error.code, typed.code,
    `${scenario.id}: code`);
  assert.equal(error.category, typed.category,
    `${scenario.id}: category`);
  assert.equal(error.retryable, typed.retryable,
    `${scenario.id}: retryable`);
  const message = String(error.message);
  assert.ok(!message.includes(".lua"),
    `${scenario.id}: message leaks a Lua path: ${message}`);
  assert.ok(!message.includes("src/aither"),
    `${scenario.id}: message leaks an internal path: ${message}`);
  assert.ok(!message.includes("Aither invoke failed"),
    `${scenario.id}: message leaks the boundary prefix: ${message}`);
}

function hostTools(scenario, calls) {
  return (scenario.tools ?? []).map((tool) => {
    let failuresLeft = tool.fail_times ?? 0;
    return {
      name: tool.name,
      description: `Conformance tool ${tool.name}`,
      inputSchema: tool.input_schema ?? { type: "object" },
      ...(tool.timeout_ms ? { timeoutMs: tool.timeout_ms } : {}),
      handler: async () => {
        calls.push(tool.name);
        if (tool.behavior === "failure"
            || (tool.behavior === "fail_then_result" && failuresLeft > 0)) {
          failuresLeft -= 1;
          const error = new Error(tool.message);
          error.code = tool.code;
          throw error;
        }
        if (tool.behavior === "sleep") {
          await new Promise((resolve) => setTimeout(resolve, tool.sleep_ms));
        }
        if (tool.behavior === "invalid_result") {
          const circular = {};
          circular.self = circular;
          return circular;
        }
        if (tool.behavior === "result_repeat") {
          return "a".repeat(tool.repeat_count) + (tool.repeat_suffix ?? "");
        }
        return tool.result;
      }
    };
  });
}

async function openRuntime(scenario, calls, observedEvents = []) {
  const config = scenario.aitherons_enabled ? { aitherons_enabled: true } : {};
  if (scenario.script) {
    config.chat = fakeProvider(scenario.script);
  }
  if (scenario.chat_providers) {
    config.chat_providers = Object.fromEntries(
      Object.entries(scenario.chat_providers).map(([name, named]) => [
        name,
        fakeProvider(named.script, { model: named.model })
      ]));
  }
  if (scenario.kind === "embed") {
    config.embedding = { provider: "fake", dimensions: scenario.dimensions };
  }
  if (scenario.embedding_dimensions !== undefined) {
    config.embedding = {
      provider: "fake",
      dimensions: scenario.embedding_dimensions
    };
  }
  if (scenario.vector_store) {
    config.vector_store = { provider: scenario.vector_store };
  }
  if (scenario.session_store) {
    config.session_store = { provider: scenario.session_store };
  }
  if (scenario.session_store_config) {
    config.session_store = scenario.session_store_config;
  }
  if (scenario.max_resident_aitherons !== undefined) {
    config.max_resident_aitherons = scenario.max_resident_aitherons;
  }
  if (scenario.max_tool_steps !== undefined) {
    config.max_tool_steps = scenario.max_tool_steps;
  }
  if (scenario.max_tool_result_bytes !== undefined) {
    config.max_tool_result_bytes = scenario.max_tool_result_bytes;
  }
  if (scenario.runtime_token_counter !== undefined) {
    config.token_counter = scenario.runtime_token_counter;
  }
  if (scenario.observability !== undefined) {
    config.observability = scenario.observability;
  }
  const runtime = await createRuntime(config, {
    tools: hostTools(scenario, calls),
    ...(scenario.collect === "callback"
      ? { onEvent: (event) => observedEvents.push(event) }
      : {})
  });
  await runtime.start();
  return runtime;
}

// The snapshot carries more fields than a scenario pins down; every
// declared field must match exactly, nested objects included.
function checkSnapshotSubset(expected, actual, path = "context_snapshot") {
  for (const [key, value] of Object.entries(expected)) {
    if (value !== null && typeof value === "object"
        && !Array.isArray(value)) {
      assert.ok(actual?.[key] !== null
        && typeof actual?.[key] === "object",
      `${path}.${key} should be an object`);
      checkSnapshotSubset(value, actual[key], `${path}.${key}`);
    } else {
      assert.deepEqual(actual?.[key], value, `${path}.${key}`);
    }
  }
}

function checkExpectations(scenario, outcome) {
  const expect = scenario.expect;
  if (expect.content !== undefined) assert.equal(outcome.content, expect.content);
  if (expect.content_parts !== undefined) {
    assert.deepEqual(outcome.contentParts, expect.content_parts);
  }
  if (expect.text_content !== undefined) {
    assert.equal(outcome.textContent, expect.text_content);
  }
  if (expect.reasoning_deltas !== undefined) {
    assert.deepEqual(outcome.reasoningDeltas, expect.reasoning_deltas);
  }
  if (expect.finish_reason !== undefined) {
    assert.equal(outcome.finishReason, expect.finish_reason);
  }
  if (expect.model !== undefined) assert.equal(outcome.model, expect.model);
  if (expect.deltas !== undefined) assert.deepEqual(outcome.deltas, expect.deltas);
  if (expect.tool_calls !== undefined) {
    const actual = scenario.parallel
      ? [...outcome.calls].sort()
      : outcome.calls;
    const expected = scenario.parallel
      ? [...expect.tool_calls].sort()
      : expect.tool_calls;
    assert.deepEqual(actual, expected);
  }
  if (expect.parsed !== undefined) assert.deepEqual(outcome.parsed, expect.parsed);
  if (expect.dimensions !== undefined) {
    assert.equal(outcome.dimensions, expect.dimensions);
  }
  if (expect.prompt_tokens !== undefined) {
    assert.equal(outcome.promptTokens, expect.prompt_tokens);
  }
  if (expect.stop_reason !== undefined) {
    assert.equal(outcome.stopReason, expect.stop_reason);
  }
  if (expect.steps !== undefined) assert.equal(outcome.steps, expect.steps);
  if (expect.tool_call_count !== undefined) {
    assert.equal(outcome.toolCallCount, expect.tool_call_count);
  }
  if (expect.error_code !== undefined && scenario.kind === "agent") {
    assert.equal(outcome.errorCode, expect.error_code);
  }
  if (expect.typed_error !== undefined && scenario.kind === "agent") {
    assert.ok(outcome.error, "agent run should carry a typed error");
    assertTypedError(outcome.error, scenario);
  }
  if (expect.finished_tools !== undefined) {
    assert.deepEqual(outcome.finishedTools, expect.finished_tools);
  }
  if (expect.remember_id_prefix !== undefined) {
    assert.ok(outcome.rememberIds?.length > 0,
      "scenario should remember at least one fact");
    for (const documentId of outcome.rememberIds) {
      assert.ok(documentId.startsWith(expect.remember_id_prefix),
        `document id ${documentId} should start with `
          + expect.remember_id_prefix);
    }
  }
  if (expect.context_snapshot !== undefined) {
    checkSnapshotSubset(expect.context_snapshot, outcome.contextSnapshot);
  }
  if (expect.context_event_types !== undefined) {
    assert.deepEqual(
      outcome.contextSnapshot.context_events.map((event) => event.type),
      expect.context_event_types);
  }
  if (expect.peer_content !== undefined) {
    assert.equal(outcome.peerContent, expect.peer_content);
  }
  if (expect.peer_context_snapshot !== undefined) {
    checkSnapshotSubset(
      expect.peer_context_snapshot,
      outcome.peerContextSnapshot,
      "peer_context_snapshot");
  }
  if (expect.peer_context_event_types !== undefined) {
    assert.deepEqual(
      outcome.peerContextSnapshot.context_events.map((event) => event.type),
      expect.peer_context_event_types);
  }
}

for (const scenario of matrix.scenarios) {
  const exception = scenario.exceptions?.javascript;
  test(`conformance: ${scenario.id}`, {
    skip: !hasNativeRuntime || (exception ? `documented exception: ${exception}` : false)
  }, async () => {
    const calls = [];
    if (scenario.expect.create_error_contains) {
      await assert.rejects(
        openRuntime(scenario, calls),
        (error) => {
          assert.ok(String(error.message)
            .includes(scenario.expect.create_error_contains));
          assertNoDuplicatedErrorPrefix(error.message);
          return true;
        });
      return;
    }
    const observedEvents = [];
    const runtime = await openRuntime(scenario, calls, observedEvents);
    try {
      if (scenario.expect.error_contains
          || (scenario.expect.typed_error && scenario.kind === "chat")) {
        await assert.rejects(
          runtime.chat(scenario.messages, scenario.options ?? {}),
          (error) => {
            if (scenario.expect.error_contains) {
              assert.ok(String(error.message)
                .includes(scenario.expect.error_contains)
                || error.rawCode === scenario.expect.error_contains);
            }
            assertTypedError(error, scenario);
            assert.ok(!String(error.message).includes(".lua:"),
              `error leaks Lua path: ${error.message}`);
            assertNoDuplicatedErrorPrefix(error.message);
            if (scenario.expect.error_code !== undefined) {
              assert.equal(error.rawCode, scenario.expect.error_code);
            }
            return true;
          });
        checkExpectations(scenario, { calls });
        return;
      }
      if (scenario.kind === "chat") {
        const response = await runtime.chat(scenario.messages, scenario.options ?? {});
        checkExpectations(scenario, {
          content: response.message.content,
          contentParts: contentParts(response.message),
          textContent: textContent(response.message),
          finishReason: response.finish_reason,
          model: response.model,
          parsed: response.parsed,
          calls
        });
      } else if (scenario.kind === "stream") {
        const deltas = [];
        const reasoningDeltas = [];
        let completed;
        for await (const event of await runtime.chatStream(scenario.messages)) {
          if (event.type === "delta") deltas.push(event.content);
          else if (event.type === "reasoning_delta") {
            reasoningDeltas.push(event.content);
          } else completed = event.response;
        }
        checkExpectations(scenario, {
          deltas,
          reasoningDeltas,
          content: completed.message.content,
          contentParts: contentParts(completed.message),
          textContent: textContent(completed.message),
          finishReason: completed.finish_reason,
          calls
        });
      } else if (scenario.kind === "embed") {
        const embedding = await runtime.embed(scenario.input);
        checkExpectations(scenario, {
          dimensions: embedding.vector.length,
          model: embedding.model
        });
        const again = await runtime.embed(scenario.input);
        assert.deepEqual(again.vector, embedding.vector);
      } else if (scenario.kind === "cancel") {
        const controller = new AbortController();
        let seen = 0;
        let cancelled = false;
        try {
          for await (const event of await runtime.chatStream(
              scenario.messages, {}, { signal: controller.signal })) {
            if (event.type === "delta") {
              seen += 1;
              if (seen >= scenario.cancel_after_deltas) controller.abort();
            }
          }
        } catch {
          cancelled = true;
        }
        assert.equal(cancelled, scenario.expect.cancelled);
      } else if (scenario.kind === "lifecycle") {
        const response = await runtime.chat(scenario.messages);
        checkExpectations(scenario, { content: response.message.content, calls });
        await runtime.close();
        await assert.rejects(runtime.chat(scenario.messages));
        return;
      } else if (scenario.kind === "agent") {
        const agent = scenario.agent ?? {};
        const finishedTools = [];
        const options = {
          ...(agent.max_steps !== undefined
            ? { maxSteps: agent.max_steps } : {}),
          ...(agent.max_tool_calls !== undefined
            ? { maxToolCalls: agent.max_tool_calls } : {}),
          ...(agent.max_total_tokens !== undefined
            ? { maxTotalTokens: agent.max_total_tokens } : {}),
          ...(agent.max_duration_ms !== undefined
            ? { maxDurationMs: agent.max_duration_ms } : {}),
          ...(agent.tool_retries !== undefined
            ? { toolRetries: agent.tool_retries } : {}),
          ...(agent.approval_tools !== undefined
            ? {
                approval: {
                  tools: agent.approval_tools,
                  ...(agent.approval_timeout_ms !== undefined
                    ? { timeoutMs: agent.approval_timeout_ms } : {}),
                  handler: async () => {
                    if (agent.approval_never_resolves) {
                      // Never resolves: the approval timeout is the
                      // only possible outcome, however loaded the
                      // runner is, so no timer race decides the result.
                      await new Promise(() => {});
                    }
                    if (agent.approval_delay_ms) {
                      await new Promise((resolve) =>
                        setTimeout(resolve, agent.approval_delay_ms));
                    }
                    return agent.approval !== "deny";
                  }
                }
              }
            : {}),
          onEvent: (event) => {
            if (event.type === "tool_call_finished") {
              finishedTools.push(event.name);
            }
          }
        };
        let result;
        let content;
        if (scenario.aitherons_enabled) {
          const aitheron = await runtime.createAitheron({
            name: "conformance",
            instructions: "Answer briefly.",
            ...(scenario.aitheron_tools
              ? { tools: scenario.aitheron_tools } : {})
          });
          try {
            result = await aitheron.run(
              { role: "user", content: scenario.turns[0] }, options);
            content = result.response?.message.content;
            if (scenario.followup) {
              const followup = await aitheron.chat(
                { role: "user", content: scenario.followup });
              content = followup.message.content;
            }
          } finally {
            await aitheron.close();
          }
        } else {
          result = await runtime.runAgent(scenario.messages, options);
          content = result.response?.message.content;
        }
        checkExpectations(scenario, {
          content,
          calls,
          stopReason: result.stopReason,
          steps: result.steps,
          toolCallCount: result.toolCalls,
          errorCode: result.error?.rawCode,
          error: result.error,
          finishedTools
        });
      } else if (scenario.kind === "observability") {
        const aitheron = await runtime.createAitheron({
          name: "conformance",
          instructions: "Answer briefly.",
          sessionId: scenario.session_id,
          memory: { writePolicy: "explicit", retrieveLimit: 3 }
        });
        try {
          for (const fact of scenario.remember ?? []) {
            await aitheron.remember(fact);
          }
          // The remember write has its own trace; the assertions below
          // cover the agent run trace only.
          if (scenario.collect === "callback") {
            observedEvents.length = 0;
          } else {
            await runtime.pollObservabilityEvents();
          }
          const result = await aitheron.run(
            { role: "user", content: scenario.message }, { maxSteps: 4 });
          assert.equal(result.response?.message.content,
            scenario.expect.content);
          const events = scenario.collect === "callback"
            ? [...observedEvents]
            : (await runtime.pollObservabilityEvents()).events;
          assert.deepEqual(events.map((event) => event.type),
            scenario.expect.event_types);
          const traceIds = new Set(events.map((event) => event.trace_id));
          assert.equal(traceIds.size, 1, "one trace for the whole turn");
          const aitheronIds = new Set(
            events.map((event) => event.aitheron_id));
          assert.equal(aitheronIds.size, 1);
          assert.ok(!aitheronIds.has(undefined));
          const byType = (type) => events.filter(
            (event) => event.type === type);
          const [embedding] = byType("embedding");
          const [retrieval] = byType("retrieval");
          const providers = byType("provider");
          const [tool] = byType("tool");
          const steps = byType("agent_step");
          const [run] = byType("agent_run");
          assert.equal(embedding.parent_span_id, retrieval.span_id);
          assert.equal(providers[0].parent_span_id, steps[0].span_id);
          assert.equal(tool.parent_span_id, steps[0].span_id);
          assert.equal(steps[0].parent_span_id, run.span_id);
          assert.equal(providers[0].provider, "fake");
          assert.equal(providers[0].model, "fake-model");
          assert.equal(run.usage.total_tokens,
            scenario.expect.total_tokens);
          const serialized = JSON.stringify(events);
          for (const marker of scenario.expect.redacted) {
            assert.ok(!serialized.includes(marker),
              `event payload leaked ${marker}`);
          }
          const snapshot = await runtime.usageSnapshot();
          assert.equal(snapshot.totals.total_tokens,
            scenario.expect.total_tokens);
          assert.equal(snapshot.totals.provider_calls,
            scenario.expect.provider_calls);
          assert.equal(snapshot.totals.tool_calls,
            scenario.expect.tool_calls);
          if (scenario.expect.cost_amount === null) {
            assert.equal(snapshot.totals.cost, undefined,
              "cost must be absent without a price table");
            for (const event of providers) {
              assert.equal(event.cost, undefined);
            }
          } else {
            assert.equal(snapshot.totals.cost.amount,
              scenario.expect.cost_amount);
            assert.equal(snapshot.totals.cost.currency,
              scenario.expect.cost_currency);
            assert.equal(providers[0].cost.amount,
              scenario.expect.cost_amount / 2);
          }
          assert.equal(snapshot.by_aitheron.length, 1);
          assert.equal(snapshot.by_aitheron[0].total_tokens,
            scenario.expect.total_tokens);
        } finally {
          await aitheron.close();
        }
      } else if (scenario.kind === "aitheron") {
        const aitheronOptions = scenario.aitheron ?? {};
        const buildConfig = (name, sessionId) => ({
          name,
          instructions: aitheronOptions.instructions ?? "Answer briefly.",
          ...(sessionId ? { sessionId } : {}),
          ...(scenario.aitheron_tools ? { tools: scenario.aitheron_tools } : {}),
          ...(scenario.aitheron_provider
            ? { provider: scenario.aitheron_provider }
            : {}),
          ...(aitheronOptions.context_budget !== undefined
            ? { contextBudget: aitheronOptions.context_budget }
            : {}),
          ...(aitheronOptions.token_counter !== undefined
            ? {
                tokenCounter: typeof aitheronOptions.token_counter === "string"
                  ? aitheronOptions.token_counter
                  : { bytesPerToken: aitheronOptions.token_counter.bytes_per_token }
              }
            : {}),
          ...(aitheronOptions.compaction !== undefined
            ? {
                compaction: {
                  ...(aitheronOptions.compaction.enabled !== undefined
                    ? { enabled: aitheronOptions.compaction.enabled } : {}),
                  ...(aitheronOptions.compaction.summarization !== undefined
                    ? {
                        summarization:
                          aitheronOptions.compaction.summarization
                      }
                    : {}),
                  ...(aitheronOptions.compaction.keep_recent_turns !== undefined
                    ? {
                        keepRecentTurns:
                          aitheronOptions.compaction.keep_recent_turns
                      }
                    : {})
                }
              }
            : {}),
          ...(aitheronOptions.memory !== undefined
            ? {
                memory: {
                  ...(aitheronOptions.memory.enabled !== undefined
                    ? { enabled: aitheronOptions.memory.enabled } : {}),
                  ...(aitheronOptions.memory.write_policy !== undefined
                    ? { writePolicy: aitheronOptions.memory.write_policy }
                    : {}),
                  ...(aitheronOptions.memory.retrieve_limit !== undefined
                    ? { retrieveLimit: aitheronOptions.memory.retrieve_limit }
                    : {})
                }
              }
            : {})
        });
        const aitheronConfig = buildConfig("conformance", scenario.session_id);
        if (scenario.expect.typed_error) {
          await assert.rejects(
            (async () => {
              const resident =
                await runtime.createAitheron(aitheronConfig);
              try {
                await resident.chat(
                  { role: "user", content: scenario.turns[0] });
              } finally {
                await resident.close().catch(() => {});
              }
            })(),
            (error) => {
              assertTypedError(error, scenario);
              return true;
            });
          return;
        }
        let aitheron = await runtime.createAitheron(aitheronConfig);
        let peer;
        try {
          const rememberIds = [];
          const rememberFacts = async () => {
            for (const fact of scenario.remember ?? []) {
              rememberIds.push(await aitheron.remember(fact));
            }
          };
          if (scenario.remember && scenario.remember_after_turn === undefined) {
            await rememberFacts();
          }
          let response;
          for (const [index, turn] of scenario.turns.entries()) {
            if (index > 0 && scenario.recreate_aitheron) {
              // Destroying and recreating the resident Aitheron with the
              // same session id proves the history comes from the
              // SessionStore, not from resident memory.
              await aitheron.close();
              aitheron = await runtime.createAitheron(aitheronConfig);
            }
            const turnMessage = typeof turn === "string"
              ? { role: "user", content: turn }
              : turn;
            if (scenario.stream_turns) {
              for await (const event of await aitheron.chatStream(
                  turnMessage)) {
                if (event.type === "completed") response = event.response;
              }
            } else {
              response = await aitheron.chat(turnMessage);
            }
            if (scenario.remember_after_turn === index + 1) {
              await rememberFacts();
            }
          }
          const outcome = {
            content: response.message.content,
            model: response.model,
            promptTokens: response.usage?.prompt_tokens,
            rememberIds,
            calls
          };
          if (scenario.expect.context_snapshot !== undefined
              || scenario.expect.context_event_types !== undefined) {
            outcome.contextSnapshot = await aitheron.contextUsageSnapshot();
          }
          if (scenario.peer_aitheron) {
            // A second resident Aitheron with its own session id proves
            // memory stays inside its namespace.
            peer = await runtime.createAitheron(buildConfig(
              scenario.peer_aitheron.name,
              scenario.peer_aitheron.session_id));
            let peerResponse;
            for (const turn of scenario.peer_aitheron.turns) {
              peerResponse = await peer.chat(
                { role: "user", content: turn });
            }
            outcome.peerContent = peerResponse.message.content;
            if (scenario.expect.peer_context_snapshot !== undefined
                || scenario.expect.peer_context_event_types !== undefined) {
              outcome.peerContextSnapshot =
                await peer.contextUsageSnapshot();
            }
          }
          checkExpectations(scenario, outcome);
        } finally {
          if (peer) await peer.close();
          await aitheron.close();
        }
      } else {
        assert.fail(`unknown scenario kind ${scenario.kind}`);
      }
    } finally {
      await runtime.close().catch(() => {});
    }
  });
}
