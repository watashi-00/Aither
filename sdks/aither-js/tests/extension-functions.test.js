import assert from "node:assert/strict";
import test from "node:test";

import { AitherRuntime } from "../sdk-js/core/runtime.js";
import { generateExtensionTypes } from "../sdk-js/core/extension-functions.js";

const declaration = {
  render: {
    description: "Prometheus text exposition",
    params: { now: { type: "float", optional: true } },
    returns: {
      type: "table",
      fields: {
        body: { type: "string" },
        registered: { type: "boolean" }
      }
    }
  },
  config: {
    params: {},
    returns: {
      type: "table",
      fields: {
        endpoint: { type: "string" },
        port: { type: "integer", min: 1, max: 65535 },
        labels: { type: "map", values: { type: "string" } },
        collectors: { type: "map", values: { type: "boolean" } }
      }
    }
  }
};

test("typed extension handle is built from the load declaration", async () => {
  const calls = [];
  const adapter = {
    create: async () => ({ id: "handle" }),
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "load_extension") {
        return {
          name: "dev.aither.metrics",
          state: "STARTED",
          functions: declaration
        };
      }
      if (method === "invoke_extension") {
        return { body: "aither_events_total 1\n", registered: true };
      }
      return null;
    },
    close: async () => {}
  };
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.loadExtension("extensions/metrics/manifest.lua", {});
  assert.deepEqual(
    Object.keys(runtime.extensionDeclaration("dev.aither.metrics")).sort(),
    ["config", "render"]
  );
  await runtime.start();
  const metrics = runtime.extensionInterface("dev.aither.metrics");
  const rendered = await metrics.render({ now: 123 });
  assert.equal(rendered.registered, true);
  assert.match(rendered.body, /aither_events_total/);
  const invokeCall = calls.find((call) => call.method === "invoke_extension");
  assert.deepEqual(invokeCall.args, [
    "dev.aither.metrics",
    "render",
    { now: 123 }
  ]);
  assert.throws(
    () => runtime.extensionInterface("example.missing"),
    /no typed function declaration/
  );
  await runtime.close();
});

test("TypeScript declarations are generated from the declaration", () => {
  const types = generateExtensionTypes(
    "dev.aither.metrics",
    declaration,
    "MetricsExtension"
  );
  assert.match(types, /export interface MetricsExtension \{/);
  assert.match(types, /render\(params: RenderParams\): Promise<RenderResult>;/);
  assert.match(types, /config\(\): Promise<ConfigResult>;/);
  assert.match(types, /now\?: number;/);
  assert.match(types, /body: string;/);
  assert.match(types, /labels: Record<string, string>;/);
  assert.match(types, /port: number;/);
  assert.match(types, /collectors: Record<string, boolean>;/);
});
