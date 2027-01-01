import assert from "node:assert/strict";
import test from "node:test";

import { AitherError, Aitheron, AitherRuntime, createRuntime } from "@aither-runtime/sdk-js";
import { AitherRuntime as CoreRuntime } from "../sdk-js/core/runtime.js";

function createAdapter(overrides = {}) {
  const calls = [];
  const adapter = {
    create: async () => ({ id: "handle" }),
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "chat") {
        return { model: "fake", message: { role: "assistant", content: "ok" } };
      }
      if (method === "aitheron_chat") {
        return { model: "fake", message: { role: "assistant", content: "remembered" } };
      }
      if (method === "create_aitheron") {
        return 9;
      }
      if (method === "open_chat_stream") {
        return 7;
      }
      if (method === "open_aitheron_chat_stream") {
        return 8;
      }
      if (method === "aitheron_remember") {
        return "aither-memory:conversation-1:0123456789abcdef";
      }
      if (method === "aitheron_context_usage") {
        return {
          context_budget: 10,
          context_usage: 5,
          context_usage_history: [],
          compaction: {
            enabled: true,
            summarization: "deterministic",
            keep_recent_turns: 2
          },
          memory: {
            enabled: true,
            write_policy: "explicit",
            retrieve_limit: 3
          },
          compaction_stats: {
            count: 1,
            turns_compacted: 3,
            tokens_before: 267,
            tokens_after: 218,
            tokens_saved: 49,
            last_tokens_before: 267,
            last_tokens_after: 218,
            last_tokens_saved: 49,
            summarization_failures: 0
          },
          memory_stats: {
            writes: 1,
            retrievals: 1,
            retrieved: 1,
            retrieval_failures: 0,
            last_retrieved: 1
          },
          context_events: [
            {
              type: "memory_write",
              document_id: "aither-memory:conversation-1:0123456789abcdef"
            },
            { type: "memory_retrieval", retrieved: 1, dropped: 0 }
          ],
          token_counter_errors: 0
        };
      }
      if (method === "persistence_status") {
        return {
          session_store: {
            pending: 2,
            failed: 1,
            oldest_pending_sequence: 8,
            last_error: "connection lost",
            bytes: 4096,
            max_bytes: 16777216
          },
          vector_store: {
            pending: 0,
            failed: 0,
            bytes: 128
          }
        };
      }
      if (method === "retry_persistence") {
        return {
          session_store: {
            attempted: 1,
            delivered: 0,
            remaining: 2,
            last_error: "connection lost"
          },
          vector_store: { attempted: 0, delivered: 0, remaining: 0 }
        };
      }
      if (method === "retrieve" || method === "embed_many") {
        return [];
      }
      if (method === "next_chat_stream") {
        return { type: "completed", response: { model: "fake" } };
      }
      return null;
    },
    close: async () => calls.push({ method: "destroy" }),
    ...overrides
  };
  return { adapter, calls };
}

test("runtime serializes native operations and closes in lifecycle order", async () => {
  let activeCalls = 0;
  let peakCalls = 0;
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      activeCalls++;
      peakCalls = Math.max(peakCalls, activeCalls);
      await new Promise((resolve) => setTimeout(resolve, 5));
      activeCalls--;
      return method === "chat"
        ? { model: "fake", message: { role: "assistant", content: "ok" } }
        : null;
    }
  });
  const runtime = await AitherRuntime.create({}, { adapter });

  await runtime.start();
  const [first, second] = await Promise.all([
    runtime.chat([{ role: "user", content: "one" }]),
    runtime.embed("two")
  ]);
  await runtime.close();

  assert.equal(first.model, "fake");
  assert.equal(second, null);
  assert.equal(peakCalls, 1);
  assert.deepEqual(calls.map(({ method }) => method), [
    "start",
    "chat",
    "embed",
    "stop",
    "destroy"
  ]);
  assert.equal(runtime.status, "closed");
});

test("chat responses pass structured output parsed values through", async () => {
  const parsed = { answer: "hi", confidence: 0.9 };
  const structuredResponse = {
    model: "fake",
    message: { role: "assistant", content: JSON.stringify(parsed) },
    finish_reason: "stop",
    usage: { prompt_tokens: 5, completion_tokens: 10, total_tokens: 15 },
    parsed
  };
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "chat") return structuredResponse;
      if (method === "aitheron_chat") return structuredResponse;
      if (method === "create_aitheron") return 9;
      if (method === "open_chat_stream") return 7;
      if (method === "next_chat_stream") {
        return { type: "completed", response: structuredResponse };
      }
      return null;
    },
    createCancellationToken: () => ({ id: 22 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({
    aitherons_enabled: true
  }, { adapter });
  await runtime.start();

  const direct = await runtime.chat([{ role: "user", content: "hi" }]);
  assert.deepEqual(direct.parsed, parsed);

  const aitheron = await runtime.createAitheron({
    name: "structured",
    instructions: "Be helpful."
  });
  const resident = await aitheron.chat({ role: "user", content: "hi" });
  assert.deepEqual(resident.parsed, parsed);
  await aitheron.close();

  const stream = await runtime.chatStream([{ role: "user", content: "hi" }]);
  let completed = null;
  for await (const event of stream) {
    if (event.type === "completed") {
      completed = event;
    }
  }
  assert.ok(completed, "stream should complete");
  assert.deepEqual(completed.response.parsed, parsed);

  await runtime.close();
});

test("runtime exposes typed Aitheron and persistence operations", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create({
    aitherons_enabled: true,
    session_store: { provider: "memory" }
  }, { adapter });
  await runtime.start();

  const aitheron = await runtime.createAitheron({
    name: "support",
    instructions: "Be helpful.",
    sessionId: "conversation-1"
  });
  assert.equal(aitheron.id, 9);
  assert.ok(aitheron instanceof Aitheron);
  assert.equal(aitheron.name, "support");
  assert.equal(aitheron.instructions, "Be helpful.");
  assert.equal(aitheron.sessionId, "conversation-1");

  const response = await aitheron.chat({ role: "user", content: "Remember this." });
  assert.equal(response.message.content, "remembered");
  await aitheron.clearHistory();
  const statuses = await runtime.persistenceStatus();
  assert.deepEqual(statuses, {
    session_store: {
      pending: 2,
      failed: 1,
      oldest_pending_sequence: 8,
      last_error: "connection lost",
      bytes: 4096,
      max_bytes: 16777216
    },
    vector_store: { pending: 0, failed: 0, bytes: 128 }
  });
  const retry = await runtime.retryPersistence({ force: true });
  assert.deepEqual(retry, {
    session_store: {
      attempted: 1,
      delivered: 0,
      remaining: 2,
      last_error: "connection lost"
    },
    vector_store: { attempted: 0, delivered: 0, remaining: 0 }
  });
  await aitheron.close();
  await runtime.deleteAitheronSession("conversation-1");
  await runtime.close();

  assert.deepEqual(
    calls.filter(({ method }) => [
      "create_aitheron",
      "aitheron_chat",
      "clear_aitheron_history",
      "persistence_status",
      "retry_persistence",
      "destroy_aitheron",
      "delete_aitheron_session"
    ].includes(method)),
    [
      {
        method: "create_aitheron",
        args: [{
          name: "support",
          instructions: "Be helpful.",
          session_id: "conversation-1"
        }]
      },
      {
        method: "aitheron_chat",
        args: [9, { role: "user", content: "Remember this." }, {}]
      },
      { method: "clear_aitheron_history", args: [9] },
      { method: "persistence_status", args: [] },
      { method: "retry_persistence", args: [{ force: true }] },
      { method: "destroy_aitheron", args: [9] },
      { method: "delete_aitheron_session", args: ["conversation-1"] }
    ]
  );
});

test("aitheron contextBudget validation and propagation", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create(
    { aitherons_enabled: true },
    { adapter }
  );
  await runtime.start();

  const aitheron = await runtime.createAitheron({
    name: "budget",
    instructions: "Be concise.",
    contextBudget: 10
  });
  assert.equal(aitheron.contextBudget, 10);

  const createCall = calls.find(({ method }) => method === "create_aitheron");
  assert.ok(createCall, "create_aitheron should be invoked");
  assert.equal(createCall.args[0].context_budget, 10);

  await assert.rejects(
    runtime.createAitheron({ name: "bad", instructions: "i", contextBudget: 0 }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", instructions: "i", contextBudget: -3 }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", instructions: "i", contextBudget: "10" }),
    TypeError
  );

  const usage = await aitheron.contextUsage();
  assert.equal(usage, 5);

  const usageCall = calls.find(({ method }) => method === "aitheron_context_usage");
  assert.ok(usageCall, "aitheron_context_usage should be invoked");
  assert.equal(usageCall.args[0], 9);

  await aitheron.close();
  await runtime.close();
});

test("aitheron tokenCounter validation and propagation", async () => {
  let hostConfiguration;
  const { adapter, calls } = createAdapter({
    create: async (configuration) => {
      hostConfiguration = configuration;
      return { id: "handle" };
    }
  });
  const runtime = await AitherRuntime.create(
    { aitherons_enabled: true, token_counter: "model-tokenizer" },
    { adapter }
  );
  await runtime.start();
  assert.equal(hostConfiguration.token_counter, "model-tokenizer");

  const named = await runtime.createAitheron({
    name: "named",
    instructions: "Be concise.",
    contextBudget: 100,
    tokenCounter: "model-tokenizer"
  });
  assert.equal(named.tokenCounter, "model-tokenizer");
  let createCall = calls.filter(({ method }) => method === "create_aitheron").at(-1);
  assert.equal(createCall.args[0].token_counter, "model-tokenizer");

  const ratio = await runtime.createAitheron({
    name: "ratio",
    instructions: "Be concise.",
    tokenCounter: { bytesPerToken: 3 }
  });
  assert.deepEqual(ratio.tokenCounter, { bytesPerToken: 3 });
  createCall = calls.filter(({ method }) => method === "create_aitheron").at(-1);
  assert.deepEqual(createCall.args[0].token_counter, { bytes_per_token: 3 });

  const snapshot = await named.contextUsageSnapshot();
  assert.equal(snapshot.context_usage, 5);
  assert.equal(snapshot.context_budget, 10);

  await assert.rejects(
    runtime.createAitheron({ name: "bad", tokenCounter: "" }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", tokenCounter: { bytesPerToken: 0 } }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", tokenCounter: { bytesPerToken: Number.NaN } }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", tokenCounter: () => 1 }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", tokenCounter: { charsPerToken: 4 } }),
    TypeError
  );

  await named.close();
  await ratio.close();
  await runtime.close();

  await assert.rejects(
    AitherRuntime.create({ token_counter: { bytes_per_token: -1 } }, { adapter }),
    TypeError
  );
});

test("aitheron compaction and memory validation, propagation, and remember", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create(
    { aitherons_enabled: true },
    { adapter }
  );
  await runtime.start();

  const aitheron = await runtime.createAitheron({
    name: "support",
    instructions: "Be concise.",
    sessionId: "conversation-1",
    contextBudget: 32000,
    compaction: { summarization: "deterministic", keepRecentTurns: 2 },
    memory: { retrieveLimit: 3 }
  });
  assert.deepEqual(aitheron.compaction, {
    summarization: "deterministic",
    keepRecentTurns: 2
  });
  assert.deepEqual(aitheron.memory, { retrieveLimit: 3 });

  const createCall = calls.find(({ method }) => method === "create_aitheron");
  assert.ok(createCall, "create_aitheron should be invoked");
  assert.deepEqual(createCall.args[0].compaction, {
    summarization: "deterministic",
    keep_recent_turns: 2
  });
  assert.deepEqual(createCall.args[0].memory, { retrieve_limit: 3 });

  const documentId = await aitheron.remember(
    "The customer deploys on Friday afternoons");
  assert.equal(documentId, "aither-memory:conversation-1:0123456789abcdef");
  const rememberCall = calls.find(
    ({ method }) => method === "aitheron_remember");
  assert.deepEqual(rememberCall.args, [
    9,
    "The customer deploys on Friday afternoons",
    {}
  ]);
  await assert.rejects(aitheron.remember("  "), TypeError);
  await assert.rejects(aitheron.remember(42), TypeError);

  const snapshot = await aitheron.contextUsageSnapshot();
  assert.equal(snapshot.compaction.summarization, "deterministic");
  assert.equal(snapshot.memory.write_policy, "explicit");
  assert.equal(snapshot.compaction_stats.tokens_saved, 49);
  assert.equal(snapshot.memory_stats.retrieved, 1);
  assert.equal(snapshot.context_events[0].type, "memory_write");
  assert.equal(snapshot.context_events[1].type, "memory_retrieval");

  // Declaring a policy enables it, so its prerequisites are required;
  // explicitly disabled policies need none.
  await assert.rejects(
    runtime.createAitheron({ name: "bad", compaction: {} }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", memory: {} }),
    TypeError
  );
  const disabled = await runtime.createAitheron({
    name: "disabled",
    compaction: { enabled: false },
    memory: { enabled: false }
  });
  const disabledCall = calls
    .filter(({ method }) => method === "create_aitheron").at(-1);
  assert.deepEqual(disabledCall.args[0].compaction, { enabled: false });
  assert.deepEqual(disabledCall.args[0].memory, { enabled: false });

  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      contextBudget: 100,
      compaction: { summarization: "magic" }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      contextBudget: 100,
      compaction: { keepRecentTurns: -1 }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      contextBudget: 100,
      compaction: { keep_recent_turns: 2 }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      sessionId: "s1",
      memory: { writePolicy: "silent" }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      sessionId: "s1",
      memory: { retrieveLimit: 0 }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({
      name: "bad",
      sessionId: "s1",
      memory: { retrieve_limit: 3 }
    }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", compaction: true }),
    TypeError
  );
  await assert.rejects(
    runtime.createAitheron({ name: "bad", memory: { enabled: "yes" } }),
    TypeError
  );

  await disabled.close();
  await aitheron.close();
  await runtime.close();
});

test("aitheron remember propagates Runtime errors", async () => {
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "create_aitheron") return 9;
      if (method === "aitheron_remember") {
        throw new Error(
          'Aitheron memory write_policy is "off"; '
            + "explicit memory writes are refused");
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create(
    { aitherons_enabled: true },
    { adapter }
  );
  await runtime.start();
  const aitheron = await runtime.createAitheron({
    name: "read-only",
    sessionId: "conversation-1",
    memory: { writePolicy: "off" }
  });
  await assert.rejects(
    aitheron.remember("must be refused"),
    /explicit memory writes are refused/
  );
  await aitheron.close();
  await runtime.close();
});

test("closing an Aitheron closes its streams before destroying it", async () => {
  const trace = [];
  const token = { id: 21 };
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      trace.push(method);
      if (method === "create_aitheron") return 4;
      if (method === "open_aitheron_chat_stream") return 12;
      return null;
    },
    createCancellationToken: () => token,
    registerCancellationToken: async () => trace.push("register-token"),
    unregisterCancellationToken: async () => trace.push("unregister-token"),
    cancelCancellationToken: () => trace.push("cancel-token"),
    destroyCancellationToken: () => trace.push("destroy-token")
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  const aitheron = await runtime.createAitheron({ name: "streaming" });
  await aitheron.chatStream({ role: "user", content: "Hello" });

  await aitheron.close();
  await runtime.close();

  assert.deepEqual(trace, [
    "start",
    "create_aitheron",
    "register-token",
    "open_aitheron_chat_stream",
    "cancel-token",
    "close_chat_stream",
    "unregister-token",
    "destroy-token",
    "destroy_aitheron",
    "stop"
  ]);
});

test("closing an Aitheron waits for pending stream creation and closes it", async () => {
  const trace = [];
  let resolveStream;
  const streamId = new Promise((resolve) => { resolveStream = resolve; });
  let signalOpen;
  const opening = new Promise((resolve) => { signalOpen = resolve; });
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      trace.push(method);
      if (method === "create_aitheron") return 5;
      if (method === "open_aitheron_chat_stream") {
        signalOpen();
        return streamId;
      }
      return null;
    },
    createCancellationToken: () => ({ id: 33 }),
    registerCancellationToken: async () => trace.push("register-token"),
    unregisterCancellationToken: async () => trace.push("unregister-token"),
    cancelCancellationToken: () => trace.push("cancel-token"),
    destroyCancellationToken: () => trace.push("destroy-token")
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  const aitheron = await runtime.createAitheron({ name: "pending" });
  const streamOpening = aitheron.chatStream({ role: "user", content: "Hello" });
  await opening;
  const closing = aitheron.close();
  resolveStream(19);

  await assert.rejects(streamOpening, /Aitheron has been closed/);
  await closing;
  await runtime.close();

  assert.ok(
    trace.indexOf("close_chat_stream") < trace.indexOf("destroy_aitheron"),
    "stream must close before Aitheron destruction"
  );
});

test("runtime dispatches host-owned tool requests and resumes chat streams", async () => {
  let nextCount = 0;
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "open_chat_stream") return 22;
      if (method === "next_chat_stream") {
        nextCount++;
        if (nextCount === 1) {
          return {
            type: "tool_call_requested",
            id: "host-call-1",
            name: "get_order",
            arguments: { id: "order-42" },
            timeout_ms: 500
          };
        }
        return {
          type: "completed",
          response: { model: "fake", message: { role: "assistant", content: "order ready" } }
        };
      }
      return null;
    },
    createCancellationToken: () => ({ id: 22 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({}, {
    adapter,
    tools: [{
      name: "get_order",
      description: "Look up an application order",
      inputSchema: {
        type: "object",
        properties: { id: { type: "string" } },
        required: ["id"]
      },
      timeoutMs: 500,
      handler: async (arguments_) => ({ status: "paid", id: arguments_.id })
    }]
  });
  await runtime.start();

  const response = await runtime.chat([
    { role: "user", content: "look up order 42" }
  ]);
  await runtime.close();

  assert.equal(response.message.content, "order ready");
  assert.ok(calls.some(({ method, args }) =>
    method === "submit_tool_result"
      && args[0] === 22
      && args[1] === "host-call-1"
      && args[2].ok === true
      && args[2].result.status === "paid"
  ), "host tool result is submitted to the Runtime");
});

test("public JavaScript entry uses the shared runtime with an injected adapter", async () => {
  const { adapter } = createAdapter();
  const runtime = await createRuntime({}, { adapter });

  assert.ok(runtime instanceof CoreRuntime);
  assert.equal(AitherRuntime, CoreRuntime);
  await runtime.close();
});

test("close waits for startup before stopping and destroying the handle", async () => {
  let finishStart;
  let markStarted;
  const started = new Promise((resolve) => {
    markStarted = resolve;
  });
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method) => {
      calls.push({ method });
      if (method === "start") {
        markStarted();
        await new Promise((resolve) => {
          finishStart = resolve;
        });
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  const start = runtime.start();
  await started;
  const close = runtime.close();

  finishStart();
  await Promise.all([start, close]);

  assert.deepEqual(calls.map(({ method }) => method), ["start", "stop", "destroy"]);
  assert.equal(runtime.status, "closed");
});

test("stream completion unregisters and destroys its native cancellation token", async () => {
  const token = { id: 11 };
  const cleanup = [];
  const { adapter } = createAdapter({
    createCancellationToken: () => token,
    registerCancellationToken: async () => cleanup.push("register"),
    unregisterCancellationToken: async () => cleanup.push("unregister"),
    cancelCancellationToken: () => cleanup.push("cancel"),
    destroyCancellationToken: () => cleanup.push("destroy")
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  const stream = await runtime.chatStream([{ role: "user", content: "hello" }]);
  const event = await stream.next();

  assert.equal(event.value.type, "completed");
  assert.deepEqual(cleanup, ["register", "cancel", "unregister", "destroy"]);
  await runtime.close();
});

test("failed stream setup still destroys its native token", async () => {
  const token = { id: 12 };
  const cleanup = [];
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "open_chat_stream") {
        throw new Error("opening stream failed");
      }
      return null;
    },
    createCancellationToken: () => token,
    registerCancellationToken: async () => cleanup.push("register"),
    unregisterCancellationToken: async () => cleanup.push("unregister"),
    cancelCancellationToken: () => cleanup.push("cancel"),
    destroyCancellationToken: () => cleanup.push("destroy")
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  await assert.rejects(
    runtime.chatStream([{ role: "user", content: "hello" }]),
    /opening stream failed/
  );
  assert.deepEqual(cleanup, ["register", "unregister", "destroy"]);
  await runtime.close();
});

test("close cancels stream setup that has not finished opening", async () => {
  const token = { id: 13 };
  let finishOpening;
  let markOpening;
  const opening = new Promise((resolve) => {
    markOpening = resolve;
  });
  const cleanup = [];
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "open_chat_stream") {
        markOpening();
        await new Promise((resolve) => {
          finishOpening = resolve;
        });
        return 9;
      }
      if (method === "close_chat_stream") {
        cleanup.push("close-stream");
      }
      return null;
    },
    createCancellationToken: () => token,
    registerCancellationToken: async () => cleanup.push("register"),
    unregisterCancellationToken: async () => cleanup.push("unregister"),
    cancelCancellationToken: () => cleanup.push("cancel"),
    destroyCancellationToken: () => cleanup.push("destroy")
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  const pendingStream = runtime.chatStream([{ role: "user", content: "hello" }]);
  await opening;
  const close = runtime.close();
  finishOpening();
  const [streamResult, closeResult] = await Promise.allSettled([pendingStream, close]);

  assert.equal(streamResult.status, "rejected");
  assert.equal(closeResult.status, "fulfilled");
  // Close cancels the active token first so the in-flight provider
  // request is interrupted instead of waiting for stream setup.
  assert.deepEqual(cleanup, [
    "register",
    "cancel",
    "close-stream",
    "unregister",
    "destroy"
  ]);
});

test("failed token unregister retains the token until native Runtime destruction", async () => {
  const token = { id: 14 };
  const cleanup = [];
  const { adapter } = createAdapter({
    close: async () => cleanup.push("runtime-close"),
    invoke: async (_handle, method) => {
      if (method === "open_chat_stream") {
        return 10;
      }
      if (method === "close_chat_stream") {
        cleanup.push("close-stream");
      }
      if (method === "stop") {
        cleanup.push("stop");
      }
      return null;
    },
    createCancellationToken: () => token,
    registerCancellationToken: async () => cleanup.push("register"),
    unregisterCancellationToken: async () => {
      cleanup.push("unregister");
      throw new Error("unregister failed");
    },
    cancelCancellationToken: () => cleanup.push("cancel"),
    destroyCancellationToken: () => cleanup.push("destroy")
  });
  const runtime = await createRuntime({}, { adapter });
  await runtime.start();
  const stream = await runtime.chatStream([{ role: "user", content: "hello" }]);

  await assert.rejects(stream.return(), /unregister failed/);
  assert.equal(cleanup.includes("destroy"), false);
  await runtime.close();

  assert.deepEqual(cleanup, [
    "register",
    "cancel",
    "close-stream",
    "unregister",
    "stop",
    "runtime-close",
    "destroy"
  ]);
});

test("stop is idempotent before start and after stopping", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create({}, { adapter });

  await runtime.stop();
  await runtime.start();
  await runtime.stop();
  await runtime.stop();
  assert.equal(runtime.status, "stopped");
  assert.deepEqual(
    calls.map(({ method }) => method),
    ["start", "stop"]
  );
  await runtime.close();
  await runtime.stop();
});

test("concurrent stop calls share one shutdown", async () => {
  let releaseStop;
  const stopGate = new Promise((resolve) => { releaseStop = resolve; });
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method) => {
      calls.push({ method });
      if (method === "stop") {
        await stopGate;
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  const first = runtime.stop();
  const second = runtime.stop();
  releaseStop();
  await Promise.all([first, second]);
  assert.equal(runtime.status, "stopped");
  assert.deepEqual(
    calls.map(({ method }) => method),
    ["start", "stop"]
  );
  await runtime.close();
});

test("stop during startup waits for start to settle", async () => {
  let releaseStart;
  const startGate = new Promise((resolve) => { releaseStart = resolve; });
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method) => {
      calls.push({ method });
      if (method === "start") {
        await startGate;
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  const starting = runtime.start();
  const stopping = runtime.stop();
  releaseStart();
  await starting;
  await stopping;
  assert.equal(runtime.status, "stopped");
  assert.deepEqual(
    calls.map(({ method }) => method),
    ["start", "stop"]
  );
  await runtime.close();
});

test("unknown host configuration options fail explicitly", async () => {
  const { adapter } = createAdapter();
  await assert.rejects(
    AitherRuntime.create({ timout: 5 }, { adapter }),
    /Unknown host configuration option: timout/
  );
  await assert.rejects(
    AitherRuntime.create({ tools: [] }, { adapter }),
    /second createRuntime argument/
  );
});

test("tool limits are validated and forwarded to the Runtime", async () => {
  const createConfigurations = [];
  const { adapter } = createAdapter({
    create: async (configuration) => {
      createConfigurations.push(configuration);
      return { id: "handle" };
    }
  });
  const runtime = await AitherRuntime.create({
    max_tool_steps: 65536,
    max_tool_result_bytes: 16777216
  }, { adapter });
  assert.equal(createConfigurations[0].max_tool_steps, 65536);
  assert.equal(createConfigurations[0].max_tool_result_bytes, 16777216);
  await runtime.close();

  for (const invalid of [0, -1, 1.5, "16", null, 65537]) {
    await assert.rejects(
      AitherRuntime.create({ max_tool_steps: invalid }, { adapter }),
      /max_tool_steps must be a positive integer no greater than 65536/
    );
  }
  for (const invalid of [0, -1, 1.5, "65536", null, 16777217]) {
    await assert.rejects(
      AitherRuntime.create({ max_tool_result_bytes: invalid }, { adapter }),
      /max_tool_result_bytes must be a positive integer no greater than 16777216/
    );
  }
});

test("named chat providers are accepted and forwarded to the Runtime", async () => {
  const createConfigurations = [];
  const { adapter } = createAdapter({
    create: async (configuration) => {
      createConfigurations.push(configuration);
      return { id: "handle" };
    }
  });
  const runtime = await AitherRuntime.create({
    chat: { provider: "ollama", model: "default-model" },
    chat_providers: {
      fast: { provider: "ollama", model: "fast-model" }
    },
    aitherons_enabled: true
  }, { adapter });
  assert.deepEqual(createConfigurations[0].chat_providers, {
    fast: { provider: "ollama", model: "fast-model" }
  });
  await runtime.close();
});

test("structured runtime codes surface as the error code", async () => {
  const failure = new Error(
    "Aither invoke failed: next_chat_stream: max_steps_exceeded: "
      + "chat reached max_tool_steps = 1");
  failure.code = "LUA_ERROR";
  const { adapter } = createAdapter({
    create: async () => { throw failure; }
  });
  await assert.rejects(
    AitherRuntime.create({}, { adapter }),
    (error) => error instanceof AitherError
      && error.code === "max_steps_exceeded"
      && !error.message.includes(".lua:")
  );
});

test("adapter create failures reject as AitherError", async () => {
  const failure = new Error("native create failed");
  failure.code = "LUA_ERROR";
  const { adapter } = createAdapter({
    create: async () => { throw failure; }
  });
  await assert.rejects(
    AitherRuntime.create({}, { adapter }),
    (error) => error instanceof AitherError && error.code === "internal_error"
      && error.rawCode === "internal_error"
  );
});

test("explicit native options with a supplied adapter fail instead of being ignored", async () => {
  const { adapter } = createAdapter();
  await assert.rejects(
    createRuntime({}, { adapter, nativeAddonPath: "/tmp/aither_napi.node" }),
    (error) => error instanceof TypeError
      && error.message.includes("nativeAddonPath")
      && error.message.includes("cannot be combined with a supplied adapter")
      && error.message.includes("new NapiAdapter(...)")
  );
  await assert.rejects(
    createRuntime({}, { adapter, luaPath: "/tmp/lua", bootstrapPath: "/tmp/b.lua" }),
    /luaPath, bootstrapPath|bootstrapPath, luaPath/
  );
  await assert.rejects(
    createRuntime({}, { adapter, nativeAddonpath: "/tmp/aither_napi.node" }),
    /Unknown createRuntime option: nativeAddonpath/
  );
});

test("retrieve without a positive integer limit fails before the adapter", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  await assert.rejects(runtime.retrieve("hello"), /options are required/);
  await assert.rejects(runtime.retrieve("hello", {}), /limit is required/);
  await assert.rejects(runtime.retrieve("hello", { limit: 0 }), /positive integer/);
  await assert.rejects(runtime.retrieve("hello", { limit: 1.5 }), /positive integer/);
  await assert.rejects(
    runtime.retrieve("hello", { limit: 3, hybrid: true }),
    /Unknown retrieve option: hybrid/
  );
  assert.equal(calls.some(({ method }) => method === "retrieve"), false);
  await runtime.close();
});

test("connection errors name the provider host and the next step", async () => {
  const failure = new Error("chat: transport: connection failed");
  failure.code = "LUA_ERROR";
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "chat") {
        throw failure;
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create(
    { chat: { provider: "ollama", model: "llama3.2:latest" } },
    { adapter }
  );
  await runtime.start();

  await assert.rejects(
    runtime.chat([{ role: "user", content: "hi" }]),
    (error) => error instanceof AitherError
      && error.code === "provider_connection_failed"
      && error.rawCode === "transport"
      && error.category === "provider_connection"
      && error.retryable === true
      && error.message.includes("ollama at 127.0.0.1:11434")
      && error.message.includes("Check that the provider is running")
      && error.message.includes("base_url")
  );
  await runtime.close();
});

test("connection errors name an explicit base_url host without its credentials", async () => {
  const failure = new Error("embed: transport: name resolution failed");
  failure.code = "LUA_ERROR";
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "embed") {
        throw failure;
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create(
    {
      embedding: {
        provider: "openai_compatible",
        model: "embed",
        base_url: "https://user:secret@embed.example.test:8443/v1?key=secret"
      }
    },
    { adapter }
  );
  await runtime.start();

  await assert.rejects(
    runtime.embed("hello"),
    (error) => error instanceof AitherError
      && error.code === "provider_connection_failed"
      && error.rawCode === "transport"
      && error.category === "provider_connection"
      && error.retryable === true
      && error.message.includes(
        "openai_compatible at embed.example.test:8443")
      && !error.message.includes("secret")
  );
  await runtime.close();
});

test("indexDocuments and retrieve forward chunking, filter, and min_score options", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  await runtime.indexDocuments(
    [{ id: "doc-1", text: "hello", metadata: { tenant: "acme" } }],
    { chunking: { max_chars: 100, overlap_chars: 10 }, embedding_batch_size: 4 }
  );
  await runtime.retrieve("hello", {
    limit: 3,
    filter: { tenant: "acme" },
    min_score: 0.5
  });
  await runtime.close();

  assert.deepEqual(
    calls.filter(({ method }) => ["index_documents", "retrieve"].includes(method)),
    [
      {
        method: "index_documents",
        args: [
          [{ id: "doc-1", text: "hello", metadata: { tenant: "acme" } }],
          { chunking: { max_chars: 100, overlap_chars: 10 }, embedding_batch_size: 4 }
        ]
      },
      {
        method: "retrieve",
        args: ["hello", { limit: 3, filter: { tenant: "acme" }, min_score: 0.5 }]
      }
    ]
  );
});

test("empty embedMany and retrieve results normalize to empty arrays", async () => {
  // An empty Lua table crosses the native boundary as an empty
  // object; the typed surface promises arrays.
  const { adapter } = createAdapter({
    invoke: async () => ({})
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  assert.deepEqual(await runtime.embedMany([]), []);
  assert.deepEqual(
    await runtime.retrieve("nothing", { limit: 5, min_score: 2 }), []);
  await runtime.close();
});

test("embedding migration forwards status and reindex options", async () => {
  const { adapter, calls } = createAdapter();
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();

  await runtime.embeddingIndexStatus({ batch_size: 8 });
  await runtime.reindexEmbeddings({
    source: { provider: "postgres", table_name: "old_documents", dimensions: 768 },
    delete_stale: true,
    batch_size: 16
  });
  await runtime.pruneTombstones({ retention_seconds: 60 });
  await runtime.close();

  assert.deepEqual(
    calls.filter(({ method }) =>
      ["embedding_index_status", "reindex_embeddings",
        "prune_tombstones"].includes(method)),
    [
      { method: "embedding_index_status", args: [{ batch_size: 8 }] },
      {
        method: "reindex_embeddings",
        args: [{
          source: {
            provider: "postgres",
            table_name: "old_documents",
            dimensions: 768
          },
          delete_stale: true,
          batch_size: 16
        }]
      },
      { method: "prune_tombstones", args: [{ retention_seconds: 60 }] }
    ]
  );
});

test("runAgent dispatches parallel host batches and approvals", async () => {
  const events = [
    { type: "step_started", step: 1 },
    {
      type: "approval_requested",
      step: 1,
      approvals: [{
        id: "c2",
        name: "refund_order",
        arguments: { id: "order-42" },
        timeout_ms: 1000
      }]
    },
    {
      type: "tool_calls_requested",
      step: 1,
      calls: [
        { id: "c1", name: "get_order", arguments: { id: "order-42" }, timeout_ms: 1000, attempt: 1 },
        { id: "c2", name: "refund_order", arguments: { id: "order-42" }, timeout_ms: 1000, attempt: 1 }
      ]
    },
    {
      type: "tool_call_finished", step: 1, id: "c1", name: "get_order",
      attempt: 1, ok: true, duration_ms: 3, error_code: null
    },
    {
      type: "tool_call_finished", step: 1, id: "c2", name: "refund_order",
      attempt: 1, ok: true, duration_ms: 4, error_code: null
    },
    { type: "step_completed", step: 1, tool_calls: 2, finish_reason: "tool_calls" },
    { type: "step_started", step: 2 },
    {
      type: "completed",
      step: 2,
      response: { model: "fake", message: { role: "assistant", content: "refunded" } },
      result: {
        stop_reason: "completed",
        steps: 2,
        tool_calls: 2,
        response: { model: "fake", message: { role: "assistant", content: "refunded" } },
        last_response: { model: "fake", message: { role: "assistant", content: "refunded" } },
        tool_messages: [],
        messages: [],
        usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 },
        error: null
      }
    }
  ];
  let handlerPeak = 0;
  let handlerActive = 0;
  const handler = async () => {
    handlerActive += 1;
    handlerPeak = Math.max(handlerPeak, handlerActive);
    await new Promise((resolve) => setTimeout(resolve, 20));
    handlerActive -= 1;
    return "ok";
  };
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "open_agent_stream") return 31;
      if (method === "next_chat_stream") return events.shift() ?? null;
      return null;
    },
    createCancellationToken: () => ({ id: 31 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({}, {
    adapter,
    tools: [
      {
        name: "get_order",
        inputSchema: { type: "object" },
        handler
      },
      {
        name: "refund_order",
        inputSchema: { type: "object" },
        handler
      }
    ]
  });
  await runtime.start();
  const seen = [];
  const result = await runtime.runAgent(
    [{ role: "user", content: "refund order-42" }],
    {
      maxSteps: 4,
      approval: {
        tools: ["refund_order"],
        handler: async (request) => {
          assert.equal(request.name, "refund_order");
          assert.equal(request.step, 1);
          return true;
        }
      },
      onEvent: (event) => seen.push(event.type)
    }
  );
  await runtime.close();

  assert.equal(result.stopReason, "completed");
  assert.equal(result.steps, 2);
  assert.equal(result.toolCalls, 2);
  assert.equal(result.response.message.content, "refunded");
  assert.equal(handlerPeak, 2, "host handlers in one batch run in parallel");
  assert.ok(seen.includes("approval_requested"));
  assert.ok(calls.some(({ method, args }) =>
    method === "submit_tool_approval"
      && args[1] === "c2"
      && args[2].approved === true));
  const open = calls.find(({ method }) => method === "open_agent_stream");
  assert.equal(open.args[1].max_steps, 4);
  assert.deepEqual(open.args[1].approval.tools, ["refund_order"]);
});

test("runAgent rejects invalid options before opening a stream", async () => {
  const { adapter, calls } = createAdapter({
    createCancellationToken: () => ({ id: 1 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  await assert.rejects(
    runtime.runAgent([], { maxStepz: 2 }),
    /Unknown agent run option/);
  await assert.rejects(
    runtime.runAgent([], { approval: { tools: ["refund_order"] } }),
    /approval\.handler/);
  await assert.rejects(
    runtime.runAgent([], { maxSteps: 0 }),
    /maxSteps/);
  assert.ok(!calls.some(({ method }) => method === "open_agent_stream"));
  await runtime.close();
});

test("runAgent throwing onEvent observer keeps the terminal result", async () => {
  const events = [
    { type: "step_started", step: 1 },
    {
      type: "completed",
      step: 1,
      response: { model: "fake", message: { role: "assistant", content: "done" } },
      result: {
        stop_reason: "completed",
        steps: 1,
        tool_calls: 0,
        response: { model: "fake", message: { role: "assistant", content: "done" } },
        last_response: { model: "fake", message: { role: "assistant", content: "done" } },
        tool_messages: [],
        messages: [],
        usage: null,
        error: null
      }
    }
  ];
  const { adapter } = createAdapter({
    invoke: async (_handle, method) => {
      if (method === "open_agent_stream") return 41;
      if (method === "next_chat_stream") return events.shift() ?? null;
      return null;
    },
    createCancellationToken: () => ({ id: 41 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  const result = await runtime.runAgent(
    [{ role: "user", content: "go" }],
    {
      onEvent: () => {
        throw new Error("observer boom");
      }
    }
  );
  assert.equal(result.stopReason, "completed");
  assert.equal(result.response.message.content, "done");
  await runtime.close();
});

test("unknown Aitheron configuration and chatOptions agent keys reject", async () => {
  const { adapter, calls } = createAdapter({
    createCancellationToken: () => ({ id: 1 }),
    registerCancellationToken: async () => {},
    unregisterCancellationToken: async () => {},
    cancelCancellationToken: () => {},
    destroyCancellationToken: () => {}
  });
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.start();
  await assert.rejects(
    runtime.createAitheron({ name: "bad", instruction: "be nice" }),
    /Unknown Aitheron configuration option: instruction/);
  await assert.rejects(
    runtime.runAgent([], { chatOptions: { max_steps: 99 } }),
    /agent run option/);
  assert.ok(!calls.some(({ method }) => method === "open_agent_stream"));
  await runtime.close();
});

test("observability configuration, handler drain, poll and snapshot", async () => {
  const calls = [];
  let pendingEvents = [
    { type: "provider", operation: "chat", sequence: 1 },
    { type: "agent_run", operation: "run", sequence: 2 }
  ];
  const adapter = {
    create: async (configuration) => {
      calls.push({ method: "create", configuration });
      return { id: "handle" };
    },
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "chat") {
        return { model: "fake", message: { role: "assistant", content: "ok" } };
      }
      if (method === "poll_observability_events") {
        const events = pendingEvents;
        pendingEvents = [];
        return { events, dropped: 0 };
      }
      if (method === "usage_snapshot") {
        return {
          enabled: true,
          totals: { provider_calls: 1, total_tokens: 15 },
          by_provider_model: [],
          by_aitheron: []
        };
      }
      return null;
    },
    close: async () => {}
  };
  const received = [];
  const runtime = await CoreRuntime.create({
    chat: { provider: "fake", model: "fake-model" },
    observability: {
      max_events: 64,
      prices: {
        currency: "USD",
        models: [{
          model: "fake-model",
          prompt_per_million: 2000,
          completion_per_million: 4000
        }]
      }
    }
  }, {
    adapter,
    onEvent: (event) => {
      received.push(event.type);
      if (event.type === "provider") {
        throw new Error("handler failure must not fail chat");
      }
    }
  });
  assert.equal(calls[0].configuration.observability.max_events, 64);
  await runtime.start();
  const response = await runtime.chat([{ role: "user", content: "hi" }]);
  assert.equal(response.message.content, "ok");
  assert.deepEqual(received, ["provider", "agent_run"]);

  const snapshot = await runtime.usageSnapshot();
  assert.equal(snapshot.totals.total_tokens, 15);
  assert.equal(snapshot.totals.cost, undefined);

  pendingEvents = [{ type: "tool", operation: "tool_call", sequence: 3 }];
  const polled = await runtime.pollObservabilityEvents();
  assert.equal(polled.events[0].type, "tool");
  assert.equal(polled.dropped, 0);
  await runtime.close();
});

test("observability configuration rejects invalid prices", async () => {
  const adapter = {
    create: async () => ({ id: "handle" }),
    invoke: async () => null,
    close: async () => {}
  };
  await assert.rejects(
    CoreRuntime.create({
      chat: { provider: "fake", model: "fake-model" },
      observability: {
        prices: {
          currency: "USD",
          models: [{
            model: "fake-model",
            prompt_per_million: -1,
            completion_per_million: 0
          }]
        }
      }
    }, { adapter }),
    /prompt_per_million must be a finite non-negative number/
  );
});

// Native handle lifecycle under failure (issue #240): volume
// create/destroy with matching destroy counts, use-after-close
// rejected, and close racing a pending operation settles both sides
// exactly once without leaking the handle.
test("lifecycle volume destroys every handle exactly once", async () => {
  let created = 0;
  let destroyed = 0;
  let aitheronsCreated = 0;
  let aitheronsDestroyed = 0;
  for (let cycle = 0; cycle < 25; cycle++) {
    const { adapter } = createAdapter({
      create: async () => {
        created++;
        return { id: `handle-${cycle}` };
      },
      invoke: async (_handle, method) => {
        if (method === "create_aitheron") {
          aitheronsCreated++;
          return aitheronsCreated;
        }
        if (method === "destroy_aitheron") {
          aitheronsDestroyed++;
        }
        if (method === "aitheron_chat") {
          return {
            model: "fake",
            message: { role: "assistant", content: "remembered" }
          };
        }
        return null;
      },
      close: async () => {
        destroyed++;
      }
    });
    const runtime = await AitherRuntime.create(
      { aitherons_enabled: true },
      { adapter }
    );
    await runtime.start();
    for (let index = 0; index < 4; index++) {
      const aitheron = await runtime.createAitheron({ name: "volume" });
      const response = await aitheron.chat({ role: "user", content: "hi" });
      assert.equal(response.message.content, "remembered");
      await aitheron.close();
      await aitheron.close();
      await assert.rejects(
        aitheron.chat({ role: "user", content: "closed" }),
        /Aitheron has been closed/
      );
    }
    await runtime.close();
    await runtime.close();
    assert.equal(runtime.status, "closed");
    await assert.rejects(
      runtime.chat([{ role: "user", content: "late" }]),
      /closed/
    );
    await assert.rejects(runtime.createAitheron({ name: "late" }), /closed/);
  }
  assert.equal(created, 25);
  assert.equal(destroyed, 25);
  assert.equal(aitheronsCreated, 100);
  assert.equal(aitheronsDestroyed, 100);
});

test("close racing a pending operation settles both exactly once", async () => {
  for (let cycle = 0; cycle < 5; cycle++) {
    let releaseChat;
    let chatStarted;
    const started = new Promise((resolve) => { chatStarted = resolve; });
    let destroys = 0;
    const { adapter } = createAdapter({
      invoke: async (_handle, method) => {
        if (method === "chat") {
          chatStarted();
          await new Promise((resolve) => { releaseChat = resolve; });
          return {
            model: "fake",
            message: { role: "assistant", content: "ok" }
          };
        }
        return null;
      },
      close: async () => {
        destroys++;
      }
    });
    const runtime = await AitherRuntime.create({}, { adapter });
    await runtime.start();
    const pending = runtime.chat([{ role: "user", content: "hi" }]);
    await started;
    const closing = runtime.close();
    const closingAgain = runtime.close();
    releaseChat();
    const [chatResult, closeResult, closeAgainResult] =
      await Promise.allSettled([pending, closing, closingAgain]);
    assert.equal(closeResult.status, "fulfilled");
    assert.equal(closeAgainResult.status, "fulfilled");
    assert.ok(
      chatResult.status === "fulfilled"
        || /closed|cancel/i.test(String(chatResult.reason)),
      `pending chat settled unexpectedly: ${chatResult.status}`
    );
    assert.equal(runtime.status, "closed");
    assert.equal(destroys, 1);
    await assert.rejects(
      runtime.chat([{ role: "user", content: "late" }]),
      /closed/
    );
  }
});

test("extensions load before start and invocation waits for running", async () => {
  const { adapter, calls } = createAdapter({
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "load_extension") {
        return { name: "example.metrics", state: "STARTED" };
      }
      if (method === "load_extensions") {
        return [{ name: "example.other", state: "STARTED" }];
      }
      if (method === "invoke_undeclared_extension") {
        return { registered: true };
      }
      return null;
    }
  });
  const runtime = await AitherRuntime.create({}, { adapter });

  const loaded = await runtime.loadExtension("extensions/metrics/manifest.lua", {});
  assert.equal(loaded.state, "STARTED");
  const discovered = await runtime.loadExtensions({ sources: [] });
  assert.equal(discovered[0].name, "example.other");
  await assert.rejects(
    runtime.invokeUndeclaredExtensionOperation("example.metrics", "config", {}),
    /requires RUNNING state/
  );
  await runtime.start();
  const config = await runtime.invokeUndeclaredExtensionOperation("example.metrics", "config", {});
  assert.equal(config.registered, true);
  await runtime.close();
  await assert.rejects(
    runtime.loadExtension("extensions/metrics/manifest.lua", {}),
    /CREATED or RUNNING state/
  );
  assert.deepEqual(
    calls.map((call) => call.method),
    ["load_extension", "load_extensions", "start", "invoke_undeclared_extension", "stop", "destroy"]
  );
});
