# Cross-SDK conformance matrix

One scenario file, two runners. `scenarios.json` defines deterministic
scenarios against the fake provider; the Java runner
(`sdks/aither-java/runtime/src/test/java/io/aither/sdk/runtime/ConformanceMatrixTest.java`)
and the JavaScript runner (`sdks/aither-js/tests/conformance.test.js`)
execute the same definitions and compare the normalized outcome: content,
finish reason, delta order, host tool call order, parsed structured
output, embedding shape, and error surface.

The matrix exists because SDK divergences used to surface in manual
testing: a whitespace-only stream delta crashed the Java mapper while
JavaScript accepted it, and a host tool timeout aborted the chat instead
of becoming a structured failure. Both are scenarios here now, so a
regression fails CI in the SDK that diverges.

Both runners already execute inside the existing SDK CI workflows
(`sdk-aither-java.yaml` through Maven, `sdk-aither-js.yaml` through
`npm test` and `bun test`); there is no separate conformance job to keep
in sync.

## Adding a scenario

1. Append an entry to `scenarios.json` with a unique `id` and a `kind`:
   `chat`, `stream`, `embed`, `cancel`, `lifecycle`, or `aitheron`.
2. Script the fake provider with `script` steps. A step carries
   `content`, `deltas`, `tool_calls`, `error`, `finish_reason`, or
   `match_contains`. Note that `match_contains` checks only the last
   message the provider receives, which for tool results is the most
   recent tool result, not the whole history.
3. Declare host tools with `tools`: `behavior` is `result`, `failure`
   (structured `code` and `message`), or `sleep` (with `sleep_ms` and
   `timeout_ms` for the deadline path).
4. State the normalized expectation in `expect`. Keep it to what both
   SDKs contractually expose; do not assert SDK-specific error classes.
5. If the runners disagree, that is the matrix working. Fix the SDK that
   diverges in the same change when the fix is small and safe. When it is
   not, open an issue and record the exception in the scenario with an
   `exceptions` entry naming the SDK, the observed behavior, and the
   issue, instead of weakening the comparison or deleting the scenario.

No live model, network, or wall-clock dependency beyond bounded tool
sleeps: the fake provider is the whole environment.
