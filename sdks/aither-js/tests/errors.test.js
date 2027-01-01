import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

import {
  AITHER_ERROR_CODES,
  AitherError,
  resolveErrorCode
} from "../sdk-js/index.js";

test("error registry mirrors the Java AitherErrorCode registry", async () => {
  const java = await readFile(
    new URL(
      "../../aither-java/runtime/src/main/java/io/aither/sdk/error/"
        + "AitherErrorCode.java",
      import.meta.url
    ),
    "utf8"
  );
  const body = java.split("ALIASES")[0];
  const entries = [...body.matchAll(
    /\(\s*"([a-z_]+)",\s*AitherErrorCategory\.([A-Z_]+),\s*(true|false)\)/g
  )].map((match) => [match[1], {
    category: match[2].toLowerCase(),
    retryable: match[3] === "true"
  }]);
  assert.equal(entries.length, 88);
  assert.deepEqual(AITHER_ERROR_CODES, Object.fromEntries(entries));
});

test("aliases and unknown codes resolve with the raw code preserved", () => {
  const transport = new AitherError("down", "transport");
  assert.equal(transport.code, "provider_connection_failed");
  assert.equal(transport.rawCode, "transport");
  assert.equal(transport.category, "provider_connection");
  assert.equal(transport.retryable, true);

  const future = new AitherError("newer runtime", "some_future_code");
  assert.equal(future.code, "unknown");
  assert.equal(future.rawCode, "some_future_code");
  assert.equal(future.category, "unknown");
  assert.equal(future.retryable, false);

  assert.equal(new AitherError("plain").code, "internal_error");
  assert.equal(resolveErrorCode("rate_limited"), "rate_limited");
  assert.equal(resolveErrorCode(""), "unknown");
});

test("runtime boundary messages parse to typed errors without prefixes", async () => {
  const { normalizeError } = await import("../sdk-js/core/errors.js");
  const cases = [
    // Real provider connection failure shape: single-word legacy
    // kind after the method prefix, detail containing a colon.
    ["Aither invoke failed: chat: transport: transport open failed: "
      + "connection failed",
     "provider_connection_failed", "transport", "provider_connection",
     true],
    ["Aither invoke failed: chat: provider_auth_failed: bad key",
     "provider_auth_failed", "provider_auth_failed", "provider_auth",
     false],
    ["src/aither/core/chat/init.lua:412: rate_limited: slow down",
     "rate_limited", "rate_limited", "provider_rate_limit", true],
    ["chat: quantum_flux_overload: the flux overloaded",
     "unknown", "quantum_flux_overload", "unknown", false],
    ["Aither invoke failed: create_aitheron: "
      + "Aitheron memory requires a configured vector_store",
     "internal_error", "internal_error", "internal", false],
    ["native create failed",
     "internal_error", "internal_error", "internal", false]
  ];
  for (const [message, code, rawCode, category, retryable] of cases) {
    const failure = new Error(message);
    failure.code = "LUA_ERROR";
    const error = normalizeError(failure);
    assert.equal(error.code, code, message);
    assert.equal(error.rawCode, rawCode, message);
    assert.equal(error.category, category, message);
    assert.equal(error.retryable, retryable, message);
    assert.ok(!error.message.includes("Aither invoke failed"), message);
    assert.ok(!error.message.includes(".lua"), message);
    assert.ok(!error.message.startsWith(`${rawCode}:`), message);
  }
});
