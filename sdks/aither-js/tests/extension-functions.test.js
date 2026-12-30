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

test("declaration document is read without loading the extension", async () => {
  const calls = [];
  const adapter = {
    create: async () => ({ id: "handle" }),
    invoke: async (_handle, method, args) => {
      calls.push({ method, args });
      if (method === "read_extension_declaration") {
        return {
          name: "dev.aither.metrics",
          version: "0.2.2",
          aither_version: "0.8.0",
          compatibility: 1,
          deprecated: false,
          functions: declaration
        };
      }
      return null;
    },
    close: async () => {}
  };
  const runtime = await AitherRuntime.create({}, { adapter });
  const document = await runtime.readExtensionDeclaration(
    "extensions/metrics/manifest.lua"
  );
  assert.equal(document.name, "dev.aither.metrics");
  assert.equal(document.version, "0.2.2");
  assert.deepEqual(calls, [{
    method: "read_extension_declaration",
    args: ["extensions/metrics/manifest.lua"]
  }]);
  // Reading registers nothing as loaded.
  assert.equal(runtime.extensionDeclaration("dev.aither.metrics"), null);
  // The document feeds build-time type generation directly.
  const types = generateExtensionTypes(
    document.name, document.functions, "MetricsExtension");
  assert.match(types, /MetricsExtension/);
  await runtime.start();
  await assert.rejects(
    runtime.invoke("read_extension_declaration", [
      "extensions/metrics/manifest.lua"
    ]),
    /managed by the SDK/
  );
});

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
      if (method === "invoke_declared_extension") {
        return { body: "aither_events_total 1\n", registered: true };
      }
      if (method === "invoke_undeclared_extension") {
        return { pong: true };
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
  const invokeCall = calls.find((call) => call.method === "invoke_declared_extension");
  assert.deepEqual(invokeCall.args, [
    "dev.aither.metrics",
    "render",
    { now: 123 }
  ]);
  assert.throws(
    () => runtime.extensionInterface("example.missing"),
    /no typed function declaration/
  );
  // Declared functions have no generic path: the undeclared escape
  // hatch and the generic invoke both reject them.
  await assert.rejects(
    runtime.invokeUndeclaredExtensionOperation(
      "dev.aither.metrics",
      "config",
      {}
    ),
    /declared function; call it through extensionInterface/
  );
  await assert.rejects(
    runtime.invokeUndeclaredExtensionCapabilityOperation(
      "metrics",
      "dev.aither.metrics",
      "config",
      {}
    ),
    /declared function; call it through extensionInterface/
  );
  await assert.rejects(
    runtime.invoke("invoke_extension", ["dev.aither.metrics", "config", {}]),
    /managed by the SDK/
  );
  await assert.rejects(
    runtime.invoke("invoke_declared_extension", [
      "dev.aither.metrics",
      "config",
      {}
    ]),
    /managed by the SDK/
  );
  await assert.rejects(
    runtime.invoke("load_extension", ["extensions/metrics/manifest.lua", {}]),
    /managed by the SDK/
  );
  const pong = await runtime.invokeUndeclaredExtensionOperation(
    "dev.aither.metrics",
    "ping",
    {}
  );
  assert.equal(pong.pong, true);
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

test("generated names use the field name without stacking the path", () => {
  const types = generateExtensionTypes(
    "dev.aither.metrics",
    {
      record: {
        params: {
          event: {
            type: "table",
            fields: {
              cost: {
                type: "table",
                optional: true,
                fields: { amount: { type: "float", optional: true } }
              },
              usage: {
                type: "table",
                optional: true,
                fields: { prompt_tokens: { type: "integer", optional: true } }
              }
            }
          }
        },
        returns: {
          type: "table",
          fields: { recorded: { type: "boolean" } }
        }
      }
    },
    "MetricsExtension"
  );
  assert.match(types, /export interface RecordParams \{\n  event: Event;\n\}/);
  assert.match(types, /export interface Event \{/);
  assert.match(types, /cost\?: Cost;/);
  assert.match(types, /usage\?: Usage;/);
  assert.doesNotMatch(types, /RecordParamsEvent/);
});

test("generated name collision names both declarations", () => {
  assert.throws(
    () => generateExtensionTypes(
      "example.colliding",
      {
        record: {
          params: {
            cost: { type: "table", fields: { amount: "float" } }
          }
        },
        snapshot: {
          params: {
            cost: { type: "table", fields: { currency: "string" } }
          }
        }
      },
      "Colliding"
    ),
    /Cost collides: declared at record\.params\.cost and snapshot\.params\.cost/
  );
});

test("optional return generates a nullable promise", () => {
  const types = generateExtensionTypes(
    "example.maybe",
    {
      maybe: {
        params: {},
        returns: { type: "string", optional: true }
      }
    },
    "MaybeExtension"
  );
  assert.match(types, /maybe\(\): Promise<string \| null>;/);
});

test("optional array items and map values are rejected, not dropped", () => {
  // The transport has no absent array item or map value, so a
  // declaration built without the Runtime loader fails here naming
  // the function and field instead of generating a type that silently
  // drops the optional marker.
  assert.throws(
    () => generateExtensionTypes(
      "example.collect",
      {
        collect: {
          params: {
            tags: {
              type: "array",
              items: { type: "string", optional: true }
            }
          }
        }
      },
      "CollectExtension"
    ),
    /collect\.params\.tags\[\] optional is not supported on array items/
  );
  assert.throws(
    () => generateExtensionTypes(
      "example.collect",
      {
        collect: {
          params: {
            labels: {
              type: "map",
              values: { type: "string", optional: true }
            }
          }
        }
      },
      "CollectExtension"
    ),
    /collect\.params\.labels\{\} optional is not supported on map values/
  );
  assert.throws(
    () => generateExtensionTypes(
      "example.collect",
      {
        collect: {
          returns: {
            type: "array",
            items: {
              type: "array",
              items: { type: "integer", optional: true }
            }
          }
        }
      },
      "CollectExtension"
    ),
    /collect\.returns\[\]\[\] optional is not supported on array items/
  );
  assert.throws(
    () => generateExtensionTypes(
      "example.collect",
      {
        collect: {
          returns: {
            type: "table",
            fields: {
              labels: {
                type: "map",
                values: { type: "string", optional: true }
              }
            }
          }
        }
      },
      "CollectExtension"
    ),
    /collect\.returns\.labels\{\} optional is not supported on map values/
  );
  // Optional stays supported where absence has a representation: the
  // array or map itself, and a field of a table inside items.
  const types = generateExtensionTypes(
    "example.collect",
    {
      collect: {
        params: {
          tags: { type: "array", optional: true, items: "string" },
          rows: {
            type: "array",
            items: {
              type: "table",
              fields: { note: { type: "string", optional: true } }
            }
          }
        },
        returns: { type: "array", optional: true, items: "string" }
      }
    },
    "CollectExtension"
  );
  assert.match(types, /tags\?: string\[\];/);
  assert.match(types, /note\?: string;/);
  assert.match(
    types,
    /collect\(params: CollectParams\): Promise<string\[\] \| null>;/);
});

test("interface name must be a valid, non-colliding identifier", () => {
  assert.throws(
    () => generateExtensionTypes("example.x", declaration, "not valid!"),
    /not a valid identifier/
  );
  assert.throws(
    () => generateExtensionTypes(
      "example.x",
      {
        greet: {
          params: { name: { type: "string" } },
          returns: { type: "string" }
        }
      },
      "GreetParams"
    ),
    /GreetParams collides/
  );
});

test("empty declared array results come back as arrays", async () => {
  const adapter = {
    create: async () => ({ id: "handle" }),
    invoke: async (_handle, method) => {
      if (method === "load_extension") {
        return {
          name: "example.tags",
          state: "STARTED",
          functions: {
            list: {
              params: {},
              returns: {
                type: "table",
                fields: {
                  tags: { type: "array", items: { type: "string" } }
                }
              }
            }
          }
        };
      }
      if (method === "invoke_declared_extension") {
        // An empty Lua table crosses the transport as an empty object.
        return { tags: {} };
      }
      return null;
    },
    close: async () => {}
  };
  const runtime = await AitherRuntime.create({}, { adapter });
  await runtime.loadExtension("extensions/tags/manifest.lua", {});
  await runtime.start();
  const tags = runtime.extensionInterface("example.tags");
  assert.deepEqual(await tags.list(), { tags: [] });
  await runtime.close();
});

test("explicit declaration name overrides the field name", () => {
  const types = generateExtensionTypes(
    "example.named",
    {
      record: {
        params: {
          cost: {
            type: "table",
            name: "EventCost",
            fields: { amount: "float" }
          }
        }
      },
      snapshot: {
        params: {
          cost: { type: "table", fields: { currency: "string" } }
        }
      }
    },
    "Named"
  );
  assert.match(types, /export interface RecordParams \{\n  cost: EventCost;\n\}/);
  assert.match(types, /export interface SnapshotParams \{\n  cost: Cost;\n\}/);
});

test("declarations the loader rejects are rejected, not generated", () => {
  const cases = [
    [{ f: { params: {}, bogus: 1 } }, /unknown declaration option bogus/],
    [{ f: { params: { x: { type: "string", bogus: true } } } },
      /unknown type option bogus/],
    [{ f: { params: { x: "array" } } }, /has unknown type array/],
    [{ f: { params: { x: { type: "array" } } } },
      /array type requires items/],
    [{ f: { returns: { type: "table", fields: {} } } },
      /fields must declare at least one field/],
    [{ f: { params: { x: { type: "integer", min: 10, max: 1 } } } },
      /min must not exceed max/],
    [{ f: { params: { x: { type: "string", optional: "yes" } } } },
      /optional must be a boolean/],
    [{ f: { description: 42, params: {} } },
      /description must be a string/],
    [{ "bad-name": { params: {} } },
      /function names must be valid identifiers/]
  ];
  for (const [invalid, pattern] of cases) {
    assert.throws(
      () => generateExtensionTypes("example.invalid", invalid, "Invalid"),
      pattern
    );
  }
});
