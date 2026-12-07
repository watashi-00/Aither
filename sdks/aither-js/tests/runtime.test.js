import assert from "node:assert/strict";
import test from "node:test";

import { AitherRuntime, createRuntime } from "@aither-runtime/sdk-js";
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
      if (method === "open_chat_stream") {
        return 7;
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
  assert.deepEqual(cleanup, ["register", "close-stream", "unregister", "destroy"]);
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
