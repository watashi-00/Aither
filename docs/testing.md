# Testing: fake provider, record/replay, and evals

Aither ships first-party testing tooling so agent behavior can be tested
deterministically against live-provider semantics without a network:
a scriptable fake provider, record/replay of real conversations, and a
small property-based eval harness. The semantics live in the shared Lua
Runtime; the Java and JavaScript SDKs only build the same
JSON-compatible provider configuration, so a scenario behaves identically
in every SDK.

## Fake provider

Configure `provider = "fake"` with a `script` of steps. Each chat or
chat-stream attempt consumes the next step, in order:

```lua
local HostBootstrap = require("aither.host.bootstrap")

local runtime = HostBootstrap({
    timeout = 30,
    tools = { allow = { "get_time" } },
    chat = {
        provider = "fake",
        script = {
            { content = "", tool_calls = {
                { name = "get_time", arguments = { zone = "UTC" } } } },
            { content = "the time is 12:00 UTC",
              match_contains = "12:00 UTC" }
        }
    }
})
```

```js
import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: fakeProvider([
    { content: "", tool_calls: [{ name: "get_time", arguments: { zone: "UTC" } }] },
    { content: "the time is 12:00 UTC", match_contains: "12:00 UTC" }
  ])
}, { tools: [getTimeTool] });
```

```java
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.AitherTool;
import io.aither.sdk.testing.FakeProvider;
import java.util.List;
import java.util.Map;

AitherTool getTimeTool = AitherTool.builder("get_time")
    .description("Return the current time in a zone")
    .inputSchema(Map.of(
        "type", "object",
        "properties", Map.of("zone", Map.of("type", "string")),
        "required", List.of("zone")))
    .handler(arguments -> Map.of("time", "12:00 UTC"))
    .build();

AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider(FakeProvider.chat(List.of(
        FakeProvider.toolCall("get_time", Map.of("zone", "UTC")),
        FakeProvider.respond("the time is 12:00 UTC"))))
    .tool(getTimeTool)
    .build()
    .start();
```

### Script steps

| Field | Meaning |
| --- | --- |
| `content` | Assistant content (default `""`) |
| `reasoning` | Reasoning text returned as a reasoning part before the content |
| `reasoning_deltas` | Streaming reasoning deltas; derived from `reasoning` when omitted |
| `provider_state` | Opaque state attached to the reasoning part, for round-trip scenarios |
| `match_history_provider_state` | Fail unless some reasoning part in the history carries this provider-state text |
| `tool_calls` | `{ { id?, name, arguments } }` for the Runtime tool loop; ids default to `fake-call-<step>-<index>` |
| `deltas` | Streaming deltas; derived from `content` when omitted |
| `delta_size` | Split `content` into fixed-size streaming deltas |
| `finish_reason` | Default `tool_calls` with tool calls, otherwise `stop` |
| `usage` | Token usage; default is a deterministic synthetic count derived from message/content byte lengths |
| `latency_ms` | Simulated latency for this step |
| `match_contains` | Fail unless the last message contains the substring, so script drift fails loudly |
| `match_not_contains` | Fail if the last message contains the substring, for example to prove a tool result was truncated |
| `match_history_contains` | Fail unless some message in the conversation contains the substring, for example to prove persisted history was loaded |
| `match_history_not_contains` | Fail if any message in the conversation contains the substring, for example to prove one Aitheron's memory did not leak into another |
| `match_top_level_options` | Fail unless the provider call carries these options at the top level, not inside the generation `options` sub-table |
| `error` | Fail the attempt: a message string, or `{ message, kind, status, retryable, retry_after, provider }`. With `deltas`, the failure surfaces mid-stream |

Provider options: `model` (default `fake-model`), `latency_ms` (default
simulated latency per call), and `on_exhausted` (`"error"` by default —
exhaustion is an explicit failure, never a silent empty response — or
`"repeat_last"`).

Retry options (`retry_max_attempts`, `retry_base_delay`,
`retry_max_delay`) behave exactly as in the bundled HTTP providers: a
retryable scripted error consumes one step per attempt and the shared
retry policy drives backoff and the `on_retry` callback. Streaming
retries only before the first delta. That makes resilience scenarios —
429 then success, mid-stream failure, structured-output repair — plain
scripts:

```lua
script = {
    { error = { message = "rate limited", kind = "upstream_http",
                status = 429, retryable = true, retry_after = 1 } },
    { content = "recovered" }
}
-- chat options: { retry_max_attempts = 3 }
```

Lua hosts can also construct the provider directly
(`require("aither.testing").FakeChat`), inject `sleep_ms`/`monotonic_ms`
to observe simulated latency and backoff without waiting, and inspect
`provider.calls` / `provider:call_count()` or `provider:reset()` between
scenarios. The fake provider declares tool and structured-output support
and accepts every provider-neutral chat option. It does not support
worker transport, so it cannot back the standalone HTTP service.

A deterministic fake embedding provider is available as
`embedding = { provider = "fake", dimensions = 8 }`: the same text always
embeds to the same unit vector. The vectors carry no semantic similarity;
they exist to test retrieval plumbing offline, not embedding quality.

## Record and replay

Record a real conversation once, then replay it in CI with zero network.
From any SDK, add `record` to the chat provider configuration:

```js
const runtime = await createRuntime({
  chat: {
    provider: "ollama",
    model: "llama3.2",
    record: { path: "tests/fixtures/recorded/support-chat.json" }
  }
});
```

```java
ChatProviderConfig recorded = FakeProvider.record(
    ChatProviderConfig.builder("ollama").model("llama3.2").build(),
    Path.of("tests/fixtures/recorded/support-chat.json"));
```

Lua hosts can wrap a provider object with
`require("aither.testing").Recorder`. Every completed exchange is
appended to the fixture file immediately. Before storage, requests and
responses are redacted: credential-shaped keys (`api_key`,
`authorization`, `token`, `secret`, `password`, `credential`, ...),
bearer tokens, `sk-...` style keys, and literal strings listed in
`record.redact_strings` never reach the file. Inline media data,
reasoning text and deltas, and provider state are likewise replaced
with `[redacted]`; replay verification treats those fields as wildcards
and replayed reasoning deltas are redacted placeholders. Message text
content is otherwise stored verbatim — review a fixture before
committing it, exactly like any other test data.

Replay with the fake provider:

```lua
chat = { provider = "fake",
         replay_path = "tests/fixtures/recorded/support-chat.json" }
```

```js
chat: replayProvider("tests/fixtures/recorded/support-chat.json")
```

```java
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.testing.FakeProvider;
import java.nio.file.Path;

AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider(FakeProvider.replay(
        Path.of("tests/fixtures/recorded/support-chat.json")))
    .build()
    .start();
```

Replay consumes exchanges in order and returns deep copies of the
recorded responses, so responses are byte-identical in every SDK,
including streaming deltas, usage, and recorded errors (kind, status,
retryable). By default each request is verified against the recorded
messages: a changed prompt fails instead of replaying a stale answer.
Pass `verify_requests = false` to opt out. A stream exchange replayed
through a non-streaming call returns its final response, and vice versa.

The fixture format is versioned JSON:

```json
{
  "version": 1,
  "kind": "aither.recorded_conversation",
  "provider": "ollama",
  "model": "llama3.2",
  "exchanges": [
    {
      "request": { "messages": [{ "role": "user", "content": "Hello" }] },
      "stream": {
        "deltas": ["Hello", ", how can I help?"],
        "response": {
          "model": "llama3.2",
          "finish_reason": "stop",
          "message": { "role": "assistant", "content": "Hello, how can I help?" }
        }
      }
    }
  ]
}
```

Each exchange carries exactly one outcome: `response`, `error`, or
`stream` (which ends in a `response` or an `error`). Recording captures
the outcome after provider-internal retries; replay reproduces that
outcome, not the individual attempts.

## Eval harness

The eval harness runs cases — one chat turn plus expected properties —
against a Runtime configuration and reports pass/fail per case, naming
the property that failed. Checks are deterministic property checks, not
model-graded judging, so reports are reproducible in CI against the fake
provider or a recorded conversation, and the same cases can evaluate a
prompt or model change against a live provider:

```lua
local Eval = require("aither.testing.eval")

local report = Eval.run({
    {
        name = "greets the user",
        input = "Say hello",
        expect = { contains = "hello" }
    },
    {
        name = "uses the clock tool",
        input = "What time is it?",
        expect = { tool_called = "get_time", contains = "12:00" }
    },
    {
        name = "answers as JSON",
        input = "Answer as JSON",
        expect = {
            schema = {
                type = "object",
                properties = { answer = { type = "string" } },
                required = { "answer" }
            }
        }
    }
}, {
    -- A fresh Runtime per case keeps fake scripts isolated. A shared
    -- started Runtime can be passed as `runtime = ...` instead.
    create_runtime = function(case)
        return build_runtime()
    end
})

print(Eval.format(report))
Eval.assert(report) -- raise in CI, naming each failing case and property
```

```text
eval: 2/3 cases passed
PASS greets the user
FAIL uses the clock tool
  tool_called: tool 'get_time' was not called
PASS answers as JSON
```

Cases carry `name`, `input` (or full `messages`), optional chat
`options`, and `expect` properties:

| Property | Meaning |
| --- | --- |
| `contains` / `not_contains` | Substring, or array of substrings, in the final content |
| `equals` | Exact final content |
| `matches` | Lua pattern the final content must match |
| `finish_reason` | Exact finish reason |
| `tool_called` / `tool_not_called` | Tool name, or array of names, from the turn's tool events |
| `schema` | JSON Schema table; final content must be JSON matching it |
| `error_contains` | The turn must fail with an error containing the substring |
| `check` | `function(result)` returning `true` or `false, message` (Lua hosts) |

`Eval.run` returns `{ total, passed, failed, ok, cases }`, where each
case carries `name`, `ok`, `failures` (`{ property, message }`), the
final `content`, tool events, and the `error` when the turn failed.

## Interleaved concurrency stress

`tests/runtime/lua/runtime/interleaved_stress_test.lua` interleaves
Aitheron chat streams, async host tools, async storage operations and
direct passive executions on one scheduler with tight in-flight, queued
and per-provider limits. Providers succeed, call local and host tools,
fail early or mid-stream, and hang on a controlled transport; a seeded
PRNG interleaves submissions, completions, cancellations, host tool
results, transport deliveries and virtual-clock advances, so deadlines
and random cancellation race without wall-clock timing. The suite asserts
that every accepted execution reaches exactly one terminal state, every
chat stream emits exactly one terminal stream event, in-flight and
queued counts return to zero with no Aitheron left busy, history and the
session store gain exactly the succeeded turns once, and shutdown in
both modes with work in flight releases the worker pool while still
delivering one terminal event per accepted execution.

The short profile (3 rounds, well under a second) runs in CI as part of
the Lua suite. The seed is printed on every run; replay a failure with
the same values:

```bash
AITHER_STRESS_SEED=149149 AITHER_STRESS_ROUNDS=3 \
  lua tests/runtime/lua/runtime/interleaved_stress_test.lua
```

For a long local soak, raise `AITHER_STRESS_ROUNDS` (for example `200`,
a few seconds) and vary `AITHER_STRESS_SEED`. The long mode is opt-in
and is not part of CI.

The same suite also runs the failure matrix from issue #240 on every
profile: mass cancellation of a full in-flight plus queued load across
chat streams, async operations and direct executions (with overload
rejected explicitly), provider disconnect mid-stream with recovery on
the same Aitheron, allocation-failure injection at the provider and
session-store boundaries, and a Lua memory check after every Runtime
stopped. Malformed provider responses are covered in
`tests/runtime/lua/providers/openai_compatible_test.lua` and corrupted
outbox recovery in
`tests/runtime/lua/persistence/outbox_store_test.lua`. Native handle
lifecycle (volume create/destroy, close racing pending operations and
cancellation, use-after-close) runs in both SDK suites:
`JniBoundarySmokeTest` for Java/JNI and the JavaScript SDK tests,
including the real Node-API bridge when the addon is built.

## This repository's CI

The Lua test suite (`scripts/run-lua-tests.sh`, part of the full
validation) runs the agent-loop, streaming, retry, record/replay, and
eval scenarios against the fake provider with zero network:
`tests/runtime/lua/testing/`. The JavaScript and Java SDK tests replay
the same committed fixture
(`tests/fixtures/recorded/support-chat.json`) through their native
bridges, which is what pins byte-identical replay across SDKs.
