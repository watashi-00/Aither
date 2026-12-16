import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { mkdtemp, readFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { createRuntime, fakeProvider, replayProvider } from "@aither-runtime/sdk-js";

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
const fixturePath = path.join(
  repositoryRoot,
  "tests",
  "fixtures",
  "recorded",
  "support-chat.json"
);

test("fakeProvider builds a deterministic provider configuration", () => {
  assert.deepEqual(
    fakeProvider([{ content: "hello" }], { model: "fake-1", latency_ms: 5 }),
    {
      provider: "fake",
      script: [{ content: "hello" }],
      model: "fake-1",
      latency_ms: 5
    }
  );
  assert.throws(() => fakeProvider([]), /non-empty array/);
  assert.throws(() => fakeProvider([{ content: "x" }], { api_key: "no" }),
    /does not support option 'api_key'/);
});

test("replayProvider accepts a fixture path or object", () => {
  assert.deepEqual(replayProvider("/tmp/fixture.json"), {
    provider: "fake",
    replay_path: "/tmp/fixture.json"
  });
  const fixture = JSON.parse(readFileSync(fixturePath, "utf8"));
  assert.deepEqual(replayProvider(fixture, { verify_requests: false }), {
    provider: "fake",
    replay: fixture,
    verify_requests: false
  });
  assert.throws(() => replayProvider(42), /path or a fixture object/);
});

test("fake provider runs the agent loop with a host tool, zero network", {
  skip: !hasNativeRuntime
}, async () => {
  const runtime = await createRuntime({
    chat: fakeProvider([
      {
        content: "",
        tool_calls: [{ name: "get_time", arguments: { zone: "UTC" } }]
      },
      { content: "the time is 12:00 UTC", match_contains: "12:00 UTC" }
    ])
  }, {
    tools: [{
      name: "get_time",
      description: "Get a time",
      inputSchema: {
        type: "object",
        properties: { zone: { type: "string" } },
        required: ["zone"]
      },
      handler: async (arguments_) => {
        assert.equal(arguments_.zone, "UTC");
        return "12:00 UTC";
      }
    }]
  });
  try {
    await runtime.start();
    const response = await runtime.chat([{ role: "user", content: "what time is it?" }]);
    assert.equal(response.message.content, "the time is 12:00 UTC");
    assert.equal(response.model, "fake-model");
  } finally {
    await runtime.close();
  }
});

test("recorded conversation replays byte-identical responses", {
  skip: !hasNativeRuntime
}, async () => {
  const fixture = JSON.parse(readFileSync(fixturePath, "utf8"));
  const runtime = await createRuntime({
    chat: replayProvider(fixturePath)
  });
  try {
    await runtime.start();
    const deltas = [];
    let completed;
    for await (const event of await runtime.chatStream([
      { role: "user", content: "Hello" }
    ])) {
      if (event.type === "delta") {
        deltas.push(event.content);
      } else {
        completed = event.response;
      }
    }
    assert.deepEqual(deltas, fixture.exchanges[0].stream.deltas);
    assert.deepEqual(completed, fixture.exchanges[0].stream.response);

    const response = await runtime.chat([
      { role: "user", content: "Hello" },
      { role: "assistant", content: "Hello, how can I help?" },
      { role: "user", content: "When does my order ship?" }
    ]);
    assert.deepEqual(response, fixture.exchanges[1].response);
  } finally {
    await runtime.close();
  }
});

test("record option writes a redacted fixture that replays", {
  skip: !hasNativeRuntime
}, async () => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "aither-record-"));
  const recordPath = path.join(directory, "conversation.json");
  const runtime = await createRuntime({
    chat: {
      ...fakeProvider([{ content: "recorded answer" }]),
      record: { path: recordPath, redact_strings: ["hunter2"] }
    }
  });
  try {
    await runtime.start();
    const response = await runtime.chat([
      { role: "user", content: "the password is hunter2" }
    ]);
    assert.equal(response.message.content, "recorded answer");
  } finally {
    await runtime.close();
  }

  const recorded = await readFile(recordPath, "utf8");
  assert.ok(!recorded.includes("hunter2"));
  assert.ok(recorded.includes("[redacted]"));

  const replay = await createRuntime({
    chat: replayProvider(recordPath, { verify_requests: false })
  });
  try {
    await replay.start();
    const response = await replay.chat([{ role: "user", content: "anything" }]);
    assert.equal(response.message.content, "recorded answer");
  } finally {
    await replay.close();
  }
});

test("provider resilience retries then falls back in configured order", {
  skip: !hasNativeRuntime
}, async () => {
  const retryable = {
    error: {
      message: "primary unavailable",
      kind: "upstream_http",
      status: 503,
      retryable: true
    }
  };
  const runtime = await createRuntime({
    chat: {
      ...fakeProvider([retryable, retryable], { model: "primary-fake" }),
      resilience: {
        retry: {
          max_attempts: 2,
          base_delay: 0.01,
          max_delay: 0.01,
          jitter: 0
        }
      },
      fallbacks: [
        fakeProvider([{ content: "fallback answer" }], {
          model: "fallback-fake"
        })
      ]
    }
  });
  try {
    await runtime.start();
    const response = await runtime.chat([
      { role: "user", content: "hello" }
    ]);
    assert.equal(response.message.content, "fallback answer");
    assert.equal(response.model, "fallback-fake");
  } finally {
    await runtime.close();
  }
});
