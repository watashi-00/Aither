import assert from "node:assert/strict";
import test from "node:test";

import { contentParts, textContent } from "@aither-runtime/sdk-js";

test("plain text stays one text part", () => {
  const message = { role: "user", content: "hello" };
  assert.deepEqual(contentParts(message), [{ type: "text", text: "hello" }]);
  assert.equal(textContent(message), "hello");
});

test("textContent excludes reasoning and media parts", () => {
  const message = {
    role: "assistant",
    content: [
      { type: "reasoning", text: "looking", provider: "fake" },
      { type: "text", text: "a cat" }
    ]
  };
  assert.equal(textContent(message), "a cat");
  assert.equal(contentParts(message).length, 2);
});
