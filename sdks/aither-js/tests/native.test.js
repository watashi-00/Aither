import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import test from "node:test";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { NapiAdapter } from "../bridge/napi/index.js";
import { AitherRuntime } from "../sdk-js/core/runtime.js";

const require = createRequire(import.meta.url);

const packageRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);
const repositoryRoot = path.resolve(packageRoot, "../..");
const addonPath = path.join(
  repositoryRoot,
  "build",
  "native",
  "aither_napi.node",
);

const platform = `${process.platform}-${process.arch}`;
const platformPackageName = `@aither-runtime/sdk-js-${platform}`;

const bundledAddonPath = path.join(
  packageRoot,
  "platforms",
  platform,
  "prebuilds",
  "aither_napi.node",
);

const installedAddonPath = (() => {
  try {
    return require.resolve(`${platformPackageName}/prebuilds/aither_napi.node`);
  } catch {
    return null;
  }
})();

const hasAvailableAddon =
  existsSync(addonPath) ||
  existsSync(bundledAddonPath) ||
  installedAddonPath !== null;

const bootstrapPath = path.join(
  packageRoot,
  "tests",
  "fixtures",
  "node-bootstrap.lua",
);

test(
  "Node-API bridge converts values through the native Shim",
  {
    skip: !existsSync(addonPath),
  },
  async () => {
    const adapter = new NapiAdapter({
      nativeAddonPath: addonPath,
      bootstrapPath,
      luaPath: "",
      luaCPath: "",
    });
    const runtime = await AitherRuntime.create({}, { adapter });

    try {
      await runtime.start();
      const value = {
        embeddedNul: "before\0after",
        values: [true, -0, 3.5],
        nested: { greeting: "Aither" },
      };
      assert.deepEqual(await runtime.invoke("echo", [value]), value);
      assert.equal(await runtime.invoke("echo", [null]), null);
      assert.equal(await runtime.invoke("count", [null, false, 0, ""]), 4);

      const cyclic = {};
      cyclic.self = cyclic;
      await assert.rejects(
        runtime.invoke("echo", [cyclic]),
        /serializable args/,
      );
      const stream = await runtime.chatStream([
        { role: "user", content: "hello" },
      ]);
      const event = await stream.next();
      assert.equal(event.value.type, "completed");
      await runtime.close();
    } finally {
      if (runtime.status !== "closed") {
        await runtime.close();
      }
    }
  },
);

test(
  "Node-API bridge loads the bundled platform addon by default",
  {
    skip: !existsSync(bundledAddonPath) && !installedAddonPath,
  },
  () => {
    new NapiAdapter();
  },
);

test(
  "Node-API bridge starts the bundled Runtime without external native paths",
  {
    skip: !hasAvailableAddon,
  },
  async () => {
    const runtime = await AitherRuntime.create(
      {
        chat: { provider: "ollama", model: "llama3.2:latest" },
      },
      { adapter: new NapiAdapter() },
    );

    try {
      await runtime.start();
      assert.equal(runtime.status, "running");
    } finally {
      await runtime.close();
    }
  },
);

// Native handle lifecycle volume (issue #240): repeated create, start,
// invoke and destroy through the real Node-API bridge, with
// use-after-close rejected instead of touching a freed handle.
test(
  "Node-API bridge survives lifecycle volume and use-after-close",
  {
    skip: !existsSync(addonPath),
  },
  async () => {
    for (let cycle = 0; cycle < 25; cycle++) {
      const adapter = new NapiAdapter({
        nativeAddonPath: addonPath,
        bootstrapPath,
        luaPath: "",
        luaCPath: "",
      });
      const runtime = await AitherRuntime.create({}, { adapter });
      await runtime.start();
      assert.equal(await runtime.invoke("echo", [cycle]), cycle);
      await runtime.close();
      await runtime.close();
      assert.equal(runtime.status, "closed");
      await assert.rejects(runtime.invoke("echo", ["late"]), /closed/);
    }
  },
);

test("Node-API bridge fails explicitly for a nonexistent nativeAddonPath", () => {
  const missingPath = path.join(
    packageRoot,
    "does-not-exist",
    "aither_napi.node",
  );
  // Even with a loadable fallback configured, the explicit path must win
  // by failing, not be skipped in favor of the fallback.
  const previousAddon = process.env.AITHER_NODE_ADDON;
  process.env.AITHER_NODE_ADDON = path.join(packageRoot, "package.json");
  try {
    assert.throws(
      () => new NapiAdapter({ nativeAddonPath: missingPath }),
      new RegExp(
        "nativeAddonPath does not exist: " +
          missingPath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"),
      ),
    );
  } finally {
    if (previousAddon === undefined) {
      delete process.env.AITHER_NODE_ADDON;
    } else {
      process.env.AITHER_NODE_ADDON = previousAddon;
    }
  }
});

test("Node-API bridge fails explicitly for a nonexistent AITHER_NODE_ADDON", () => {
  const missingPath = path.join(
    packageRoot,
    "does-not-exist",
    "aither_napi.node",
  );
  const previousAddon = process.env.AITHER_NODE_ADDON;
  process.env.AITHER_NODE_ADDON = missingPath;
  try {
    assert.throws(
      () => new NapiAdapter(),
      /AITHER_NODE_ADDON does not exist:/,
    );
  } finally {
    if (previousAddon === undefined) {
      delete process.env.AITHER_NODE_ADDON;
    } else {
      process.env.AITHER_NODE_ADDON = previousAddon;
    }
  }
});

test("Node-API bridge rejects a nativeAddonPath that is not a file", () => {
  assert.throws(
    () => new NapiAdapter({ nativeAddonPath: packageRoot }),
    /nativeAddonPath is not a file:/,
  );
  assert.throws(
    () => new NapiAdapter({ nativeAddonPath: "" }),
    /nativeAddonPath must be a non-empty string/,
  );
});
