/**
 * Deterministic fake-provider configuration helpers for tests.
 *
 * The fake provider lives in the shared Lua Runtime (`provider: "fake"`);
 * these helpers only build the JSON-compatible provider configuration, so
 * scripted scenarios behave identically in every SDK and never touch the
 * network. See docs/testing.md in the repository for the full contract:
 * script steps, record/replay fixtures, and the eval harness.
 */

function assertScript(script) {
  if (!Array.isArray(script) || script.length === 0) {
    throw new TypeError("fakeProvider script must be a non-empty array of steps");
  }
  for (const [index, step] of script.entries()) {
    if (step === null || typeof step !== "object" || Array.isArray(step)) {
      throw new TypeError(`fakeProvider script step ${index} must be an object`);
    }
  }
}

/**
 * Build a chat provider configuration for the deterministic fake provider.
 *
 * Each step is consumed by one chat/chat-stream attempt:
 * `{ content }`, `{ content, tool_calls: [{ name, arguments }] }`,
 * `{ deltas, content }`, `{ reasoning, content }`,
 * `{ error: { message, status, retryable } }`, or
 * `{ content, latency_ms }`. A step may also set `finish_reason`, `usage`,
 * `delta_size`, and the `match_contains`, `match_not_contains`,
 * `match_history_contains`, and `match_history_not_contains` assertions.
 *
 * @param {object[]} script Scripted steps, consumed in order.
 * @param {object} [options] `model`, `on_exhausted` ("error" default or
 *   "repeat_last"), and `latency_ms` (default simulated latency per call).
 * @returns {object} Provider configuration for `chat` in the host
 *   configuration passed to `createRuntime`.
 */
export function fakeProvider(script, options = {}) {
  assertScript(script);
  if (options === null || typeof options !== "object" || Array.isArray(options)) {
    throw new TypeError("fakeProvider options must be an object");
  }
  const configuration = { provider: "fake", script };
  for (const name of ["model", "on_exhausted", "latency_ms"]) {
    if (options[name] !== undefined) {
      configuration[name] = options[name];
    }
  }
  for (const name of Object.keys(options)) {
    if (!["model", "on_exhausted", "latency_ms"].includes(name)) {
      throw new TypeError(`fakeProvider does not support option '${name}'`);
    }
  }
  return configuration;
}

/**
 * Build a chat provider configuration that replays a recorded conversation
 * fixture byte-identically, with zero network access.
 *
 * @param {string|object} fixture Path to a fixture JSON file recorded with
 *   the `record` provider option, or the parsed fixture object.
 * @param {object} [options] `model` override and `verify_requests`
 *   (default true: each request must match the recorded messages).
 * @returns {object} Provider configuration for `chat`.
 */
export function replayProvider(fixture, options = {}) {
  if (typeof fixture !== "string"
      && (fixture === null || typeof fixture !== "object" || Array.isArray(fixture))) {
    throw new TypeError("replayProvider fixture must be a path or a fixture object");
  }
  if (options === null || typeof options !== "object" || Array.isArray(options)) {
    throw new TypeError("replayProvider options must be an object");
  }
  const configuration = { provider: "fake" };
  if (typeof fixture === "string") {
    configuration.replay_path = fixture;
  } else {
    configuration.replay = fixture;
  }
  for (const name of ["model", "verify_requests"]) {
    if (options[name] !== undefined) {
      configuration[name] = options[name];
    }
  }
  for (const name of Object.keys(options)) {
    if (!["model", "verify_requests"].includes(name)) {
      throw new TypeError(`replayProvider does not support option '${name}'`);
    }
  }
  return configuration;
}
