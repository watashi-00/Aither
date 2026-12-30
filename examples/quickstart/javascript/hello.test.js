import assert from "node:assert/strict";
import { test } from "node:test";
import { hello } from "./hello.js";

test("hello runs the tool loop with no key and no network", async () => {
  assert.equal(await hello(), "It is 18°C in Springfield.");
});
