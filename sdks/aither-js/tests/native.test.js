import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import test from "node:test";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { NapiAdapter } from "../bridge/napi/index.js";
import { AitherRuntime } from "../sdk-js/core/runtime.js";

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const addonPath = path.join(repositoryRoot, "build", "native", "aither_napi.node");
const bundledAddonPath = path.join(
  packageRoot,
  "prebuilds",
  `${process.platform}-${process.arch}`,
  "aither_napi.node"
);
const bootstrapPath = path.join(
  packageRoot,
  "tests",
  "fixtures",
  "node-bootstrap.lua"
);

test("Node-API bridge converts values through the native Shim", {
  skip: !existsSync(addonPath)
}, async () => {
  const adapter = new NapiAdapter({
    nativeAddonPath: addonPath,
    bootstrapPath,
    luaPath: "",
    luaCPath: ""
  });
  const runtime = await AitherRuntime.create({}, { adapter });

  try {
    await runtime.start();
    const value = {
      embeddedNul: "before\0after",
      values: [true, -0, 3.5],
      nested: { greeting: "Aither" }
    };
    assert.deepEqual(await runtime.invoke("echo", [value]), value);
    assert.equal(await runtime.invoke("echo", [null]), null);
    assert.equal(await runtime.invoke("count", [null, false, 0, ""]), 4);

    const cyclic = {};
    cyclic.self = cyclic;
    await assert.rejects(
      runtime.invoke("echo", [cyclic]),
      /serializable args/
    );
    const stream = await runtime.chatStream([{ role: "user", content: "hello" }]);
    const event = await stream.next();
    assert.equal(event.value.type, "completed");
    await runtime.close();
  } finally {
    if (runtime.status !== "closed") {
      await runtime.close();
    }
  }
});

test("Node-API bridge loads the bundled platform addon by default", {
  skip: !existsSync(bundledAddonPath)
}, () => {
  new NapiAdapter();
});

test("Node-API bridge starts the bundled Runtime without external native paths", {
  skip: !existsSync(addonPath) && !existsSync(bundledAddonPath)
}, async () => {
  const runtime = await AitherRuntime.create({
    chat: { provider: "ollama", model: "llama3.2:latest" }
  }, { adapter: new NapiAdapter() });

  try {
    await runtime.start();
    assert.equal(runtime.status, "running");
  } finally {
    await runtime.close();
  }
});
