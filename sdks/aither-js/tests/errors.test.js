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
