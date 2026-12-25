import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import http from "node:http";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { createRuntime } from "@aither-runtime/sdk-js";

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const addonPath = path.join(repositoryRoot, "build", "native", "aither_napi.node");
const bundledAddonPath = path.join(
  packageRoot,
  "prebuilds",
  `${process.platform}-${process.arch}`,
  "aither_napi.node"
);
const hasNativeRuntime = existsSync(addonPath) || existsSync(bundledAddonPath);
// These tests run a loopback provider server. The Deno CI leg runs
// without --allow-net, where listen() never settles; skip there instead
// of hanging. Node and Bun grant loopback access unconditionally.
const hasNetworkAccess = globalThis.Deno?.permissions?.querySync
  ? globalThis.Deno.permissions.querySync({ name: "net" }).state === "granted"
  : true;
const skipReason = !hasNativeRuntime || !hasNetworkAccess;

// The provider socket close is observed asynchronously by the server
// (notably under Bun), so poll briefly instead of asserting at once.
async function waitForDisconnect(provider) {
  const deadline = Date.now() + 2000;
  while (provider.state.disconnects === 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.equal(provider.state.disconnects, 1,
    "provider socket was not closed on abort");
}

// A loopback OpenAI-compatible provider whose behavior is selected by
// the last user message: "slow" answers after a long delay, "flaky"
// fails retryably at once, anything else answers immediately. It
// counts requests and client disconnects so tests can prove a
// cancelled call interrupted the socket and was never retried.
async function startProvider() {
  const state = { requests: 0, disconnects: 0, bodies: [] };
  const server = http.createServer((request, response) => {
    let body = "";
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      state.requests += 1;
      state.bodies.push(JSON.parse(body));
      const parsed = state.bodies[state.bodies.length - 1];
      const embedding = request.url.endsWith("/embeddings");
      const inputs = embedding
        ? (Array.isArray(parsed.input) ? parsed.input : [parsed.input])
        : null;
      const prompt = embedding
        ? inputs[inputs.length - 1]
        : parsed.messages[parsed.messages.length - 1].content;
      const streaming = body.includes('"stream":true');
      const answer = () => {
        if (response.destroyed) {
          return;
        }
        if (prompt === "flaky") {
          response.writeHead(503, { "content-type": "application/json" });
          response.end(JSON.stringify({
            error: { message: "temporarily unavailable" }
          }));
          return;
        }
        if (embedding) {
          response.writeHead(200, { "content-type": "application/json" });
          response.end(JSON.stringify({
            model: "cancellation-test",
            data: inputs.map((input, index) => ({
              index,
              embedding: [input.length, 1]
            }))
          }));
          return;
        }
        if (streaming) {
          response.writeHead(200, { "content-type": "text/event-stream" });
          response.end(
            'data: {"choices":[{"delta":{"content":"hi"},'
              + '"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n'
          );
          return;
        }
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({
          model: "cancellation-test",
          choices: [{
            message: { role: "assistant", content: "hi" },
            finish_reason: "stop"
          }],
          usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 }
        }));
      };
      if (prompt === "slow") {
        const timer = setTimeout(answer, 5000);
        response.on("close", () => {
          if (!response.writableEnded) {
            state.disconnects += 1;
            clearTimeout(timer);
          }
        });
      } else {
        answer();
      }
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    state,
    baseUrl: `http://127.0.0.1:${server.address().port}/v1`,
    close: () => new Promise((resolve) => server.close(resolve))
  };
}

function providerConfig(baseUrl, extra = {}) {
  return {
    provider: "openai_compatible",
    model: "cancellation-test",
    base_url: baseUrl,
    ...extra
  };
}

test("chat AbortSignal interrupts the in-flight provider call without retry or fallback", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    chat: providerConfig(provider.baseUrl, {
      resilience: {
        retry: { max_attempts: 3, base_delay: 0.01, max_delay: 0.01, jitter: 0 }
      },
      fallbacks: [providerConfig(provider.baseUrl)]
    }),
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    const started = Date.now();
    const pending = runtime.chat(
      [{ role: "user", content: "slow" }],
      {},
      { signal: controller.signal }
    );
    setTimeout(() => controller.abort(), 150);
    await assert.rejects(pending, (error) => error.name === "AbortError");
    assert.ok(Date.now() - started < 2000,
      "abort did not interrupt the provider call");
    assert.equal(provider.state.requests, 1,
      "cancelled chat was retried or fell back");
    await waitForDisconnect(provider);
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("chat AbortSignal during retry backoff stops before the next attempt", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    chat: providerConfig(provider.baseUrl, {
      resilience: {
        retry: { max_attempts: 3, base_delay: 5, max_delay: 5, jitter: 0 }
      }
    }),
    timeout: 10,
    total_timeout: 30
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    const started = Date.now();
    const pending = runtime.chat(
      [{ role: "user", content: "flaky" }],
      {},
      { signal: controller.signal }
    );
    setTimeout(() => controller.abort(), 300);
    await assert.rejects(pending, (error) => error.name === "AbortError");
    assert.ok(Date.now() - started < 2000,
      "abort did not interrupt retry backoff");
    assert.equal(provider.state.requests, 1,
      "a retry attempt started after cancellation");
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("chatStream AbortSignal interrupts while waiting for response headers", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    chat: providerConfig(provider.baseUrl),
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    const started = Date.now();
    const pending = runtime.chatStream(
      [{ role: "user", content: "slow" }],
      {},
      { signal: controller.signal }
    );
    setTimeout(() => controller.abort(), 150);
    await assert.rejects(pending, (error) => error.name === "AbortError");
    assert.ok(Date.now() - started < 2000,
      "abort did not interrupt stream opening");
    assert.equal(provider.state.requests, 1);
    await waitForDisconnect(provider);
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("Aitheron chat AbortSignal discards the incomplete turn", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    chat: providerConfig(provider.baseUrl),
    aitherons_enabled: true,
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const aitheron = await runtime.createAitheron({
      name: "cancellation",
      instructions: "Answer briefly."
    });
    const controller = new AbortController();
    const pending = aitheron.chat(
      { role: "user", content: "slow" },
      {},
      { signal: controller.signal }
    );
    setTimeout(() => controller.abort(), 150);
    await assert.rejects(pending, (error) => error.name === "AbortError");

    const response = await aitheron.chat({ role: "user", content: "fast" });
    assert.equal(response.message.content, "hi");
    const secondRequest = provider.state.bodies[provider.state.bodies.length - 1];
    const contents = secondRequest.messages.map((message) => message.content);
    assert.ok(!contents.includes("slow"),
      "cancelled turn was committed to Aitheron history");
    await aitheron.close();
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("an already-aborted chat signal never reaches the provider", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    chat: providerConfig(provider.baseUrl),
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    controller.abort();
    await assert.rejects(
      runtime.chat(
        [{ role: "user", content: "fast" }],
        {},
        { signal: controller.signal }
      ),
      (error) => error.name === "AbortError"
    );
    assert.equal(provider.state.requests, 0);
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("embed AbortSignal interrupts the in-flight provider call", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    embedding: { ...providerConfig(provider.baseUrl), provider: "openai" },
    vector_store: { provider: "memory" },
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    const started = Date.now();
    const pending = runtime.embed("slow", { signal: controller.signal });
    setTimeout(() => controller.abort(), 150);
    await assert.rejects(pending, (error) => error.name === "AbortError");
    assert.ok(Date.now() - started < 2000,
      "abort did not interrupt the embedding call");
    assert.equal(provider.state.requests, 1);
    await waitForDisconnect(provider);

    const embedding = await runtime.embed("fast");
    assert.equal(embedding.model, "cancellation-test");
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("indexDocuments AbortSignal keeps earlier batches and stops", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    embedding: { ...providerConfig(provider.baseUrl), provider: "openai" },
    vector_store: { provider: "memory" },
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    const controller = new AbortController();
    const pending = runtime.indexDocuments(
      [
        { id: "fast-doc", text: "fast" },
        { id: "slow-doc", text: "slow" }
      ],
      { embedding_batch_size: 1 },
      { signal: controller.signal }
    );
    setTimeout(() => controller.abort(), 300);
    await assert.rejects(pending, (error) => error.name === "AbortError");

    // The first batch persisted before the abort; the cancelled batch
    // was never upserted. Indexing is not atomic across batches.
    const results = await runtime.retrieve("fast", { limit: 10 });
    assert.deepEqual(
      results.map((result) => result.document.id), ["fast-doc"]);
  } finally {
    await runtime.close();
    await provider.close();
  }
});

test("retrieve AbortSignal interrupts the query embedding", {
  skip: skipReason
}, async () => {
  const provider = await startProvider();
  const runtime = await createRuntime({
    embedding: { ...providerConfig(provider.baseUrl), provider: "openai" },
    vector_store: { provider: "memory" },
    timeout: 10,
    total_timeout: 10
  });
  try {
    await runtime.start();
    await runtime.indexDocuments([{ id: "doc", text: "fast" }]);
    const controller = new AbortController();
    const pending = runtime.retrieve(
      "slow", { limit: 1 }, { signal: controller.signal });
    setTimeout(() => controller.abort(), 150);
    await assert.rejects(pending, (error) => error.name === "AbortError");
    await waitForDisconnect(provider);
  } finally {
    await runtime.close();
    await provider.close();
  }
});
