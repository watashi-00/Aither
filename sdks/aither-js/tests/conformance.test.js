import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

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

async function openRuntime(scenario, calls) {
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
  if (scenario.session_store) {
    config.session_store = { provider: scenario.session_store };
  }
  if (scenario.max_tool_steps !== undefined) {
    config.max_tool_steps = scenario.max_tool_steps;
  }
  if (scenario.max_tool_result_bytes !== undefined) {
    config.max_tool_result_bytes = scenario.max_tool_result_bytes;
  }
  const runtime = await createRuntime(config, { tools: hostTools(scenario, calls) });
  await runtime.start();
  return runtime;
}

function checkExpectations(scenario, outcome) {
  const expect = scenario.expect;
  if (expect.content !== undefined) assert.equal(outcome.content, expect.content);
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
  if (expect.finished_tools !== undefined) {
    assert.deepEqual(outcome.finishedTools, expect.finished_tools);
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
        (error) => String(error.message)
          .includes(scenario.expect.create_error_contains));
      return;
    }
    const runtime = await openRuntime(scenario, calls);
    try {
      if (scenario.expect.error_contains) {
        await assert.rejects(
          runtime.chat(scenario.messages, scenario.options ?? {}),
          (error) => {
            assert.ok(String(error.message)
              .includes(scenario.expect.error_contains));
            assert.ok(!String(error.message).includes(".lua:"),
              `error leaks Lua path: ${error.message}`);
            if (scenario.expect.error_code !== undefined) {
              assert.equal(error.code, scenario.expect.error_code);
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
          finishReason: response.finish_reason,
          model: response.model,
          parsed: response.parsed,
          calls
        });
      } else if (scenario.kind === "stream") {
        const deltas = [];
        let completed;
        for await (const event of await runtime.chatStream(scenario.messages)) {
          if (event.type === "delta") deltas.push(event.content);
          else completed = event.response;
        }
        checkExpectations(scenario, {
          deltas,
          content: completed.message.content,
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
          errorCode: result.error?.code,
          finishedTools
        });
      } else if (scenario.kind === "aitheron") {
        const aitheronOptions = scenario.aitheron ?? {};
        const aitheronConfig = {
          name: "conformance",
          instructions: aitheronOptions.instructions ?? "Answer briefly.",
          ...(scenario.session_id ? { sessionId: scenario.session_id } : {}),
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
            : {})
        };
        let aitheron = await runtime.createAitheron(aitheronConfig);
        let response;
        for (const [index, turn] of scenario.turns.entries()) {
          if (index > 0 && scenario.recreate_aitheron) {
            // Destroying and recreating the resident Aitheron with the
            // same session id proves the history comes from the
            // SessionStore, not from resident memory.
            await aitheron.close();
            aitheron = await runtime.createAitheron(aitheronConfig);
          }
          response = await aitheron.chat({ role: "user", content: turn });
        }
        checkExpectations(scenario, {
          content: response.message.content,
          model: response.model,
          promptTokens: response.usage?.prompt_tokens,
          calls
        });
        await aitheron.close();
      } else {
        assert.fail(`unknown scenario kind ${scenario.kind}`);
      }
    } finally {
      await runtime.close().catch(() => {});
    }
  });
}
