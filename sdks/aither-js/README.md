# Aither JavaScript SDK

The JavaScript SDK embeds the Aither Runtime in a Node-API native addon and
provides an asynchronous JavaScript API for chat, embeddings, indexing,
retrieval, and Lua extensions. The JavaScript implementation is shared with
TypeScript through declaration files; TypeScript does not use a separate
runtime implementation. The public npm package is
[`@aither-runtime/sdk-js`](https://www.npmjs.com/package/@aither-runtime/sdk-js).

## Package layout

The npm distribution consists of five packages:

- `@aither-runtime/sdk-js`: shared JavaScript API, TypeScript declarations,
  Node-API bridge, and Lua Runtime sources.
- `@aither-runtime/sdk-js-linux-x64`: Linux x64 native binaries, Lua native
  modules, and required OpenSSL runtime libraries.
- `@aither-runtime/sdk-js-linux-arm64`: Linux ARM64 native binaries, Lua
  native modules, and required OpenSSL runtime libraries.
- `@aither-runtime/sdk-js-win32-x64`: Windows x64 native binaries, Lua native
  modules, and required OpenSSL runtime libraries.
- `@aither-runtime/sdk-js-darwin-arm64`: macOS arm64 native binaries, Lua
  native modules, and required OpenSSL runtime libraries.

The main package declares the platform packages as optional dependencies.
npm automatically selects the package matching the current operating system
and architecture.

- [`bridge/napi/`](./bridge/napi/) loads the addon and adapts it to the shared
  JavaScript runtime.
- [`sdk-js/`](./sdk-js/) contains the JavaScript API and runtime lifecycle.
- [`sdk-ts/`](./sdk-ts/) contains TypeScript declarations for that API.

The native source in the repository's `native/` directory is not needed by
consumers. The published packages include Aither's Apache-2.0 `LICENSE`,
Lua's MIT `LUA-LICENSE.txt`, and the OpenSSL license with the corresponding
platform binaries.

The package exports the full API from `@aither-runtime/sdk-js`, the runtime-only
surface from `@aither-runtime/sdk-js/core`, and the native bridge from
`@aither-runtime/sdk-js/adapters/napi`.

## Install

Install the main package from npm:

```bash
npm install @aither-runtime/sdk-js
```

The main package declares the four platform native packages as optional
dependencies. npm automatically installs the matching package for the
current operating system and architecture. Applications do not need to
install the platform package manually.

Supported platforms:

| Platform | Package | Notes |
| --- | --- | --- |
| Linux x64 | `sdk-js-linux-x64` | Built and tested on Ubuntu 22.04 |
| Linux ARM64 | `sdk-js-linux-arm64` | Built and tested on Ubuntu 22.04 ARM |
| Windows x64 | `sdk-js-win32-x64` | Built and tested on Windows 2022 |
| macOS arm64 | `sdk-js-darwin-arm64` | Apple Silicon, macOS 11 or newer |

macOS Intel is not built. Other platforms fail at load time with an
explicit error naming the platform. See `native/platforms.json` for the
platform registry.

The package is ESM-only; CommonJS `require()` is not supported. Consumers need
Node.js 22 or newer (or Bun / Deno 2.x), but do not need to install Lua,
OpenSSL, CMake, a C compiler, or separate Aither native libraries.

The package does not include model weights or a model provider; configure a
provider available to the host.


## Quickstart

Prerequisites: Node.js 22+ and a supported platform from the table
above. No API key, no Ollama, and no provider account are needed for
the first run: the scripted fake provider drives the same Runtime
tool loop a real provider would.

```bash
npm install @aither-runtime/sdk-js
```

```js
import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: fakeProvider([
    {
      content: "",
      tool_calls: [{ name: "get_weather", arguments: { city: "Springfield" } }],
    },
    { content: "It is 18°C in Springfield.", match_contains: "18°C" },
  ]),
}, {
  tools: [{
    name: "get_weather",
    description: "Get the current temperature for a city",
    inputSchema: {
      type: "object",
      properties: { city: { type: "string" } },
      required: ["city"],
    },
    handler: async () => "18°C",
  }],
});

try {
  await runtime.start();
  const response = await runtime.chat([
    { role: "user", content: "What is the weather in Springfield?" },
  ]);
  console.log(response.message.content);
} finally {
  await runtime.close();
}
```

This prints `It is 18°C in Springfield.` The same program runs as
cloned from the repository with `npm ci --prefix
examples/quickstart/javascript` and `npm run hello --prefix
examples/quickstart/javascript`. The fake provider is also the testing
surface; see [Testing with the fake provider](#testing-with-the-fake-provider)
below and the [testing guide](../../docs/testing.md).

### Then connect a real provider

Swap only the provider configuration; tools, lifecycle, and chat calls
stay as above. For a fully local model, install
[Ollama](https://ollama.com), run `ollama pull llama3.2`, and use:

```js
import { createRuntime } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" },
});
try {
  await runtime.start();
  const response = await runtime.chat([
    { role: "user", content: "What is Aither?" },
  ]);
  console.log(response.message.content);
} finally {
  await runtime.close();
}
```

No local model? Point the chat provider at a hosted or local
OpenAI-compatible endpoint (LM Studio, vLLM, llama.cpp server, OpenRouter,
or any Chat Completions API) instead:

```js
const runtime = await createRuntime({
  chat: {
    provider: "openai_compatible",
    model: "your-model-name",
    base_url: "http://127.0.0.1:1234/v1", // LM Studio default
    // api_key: process.env.PROVIDER_API_KEY // when the endpoint requires one
  },
});
```

Hosted OpenAI and Anthropic providers work the same way with
`provider: "openai"` or `provider: "anthropic"` plus `model` and `api_key`
(read from your secret manager or environment, never committed). Embeddings
and retrieval additionally need an embedding model, e.g.
`ollama pull nomic-embed-text`, or the same `openai_compatible` provider
pointed at a compatible server's Embeddings API; see the retrieval
example below.

## Public API

| Export                                                                                                                     | Purpose                                                                                |
| -------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `createRuntime(...)`                                                                                                       | Creates an `AitherRuntime` using the default Node-API adapter, or an injected adapter. |
| `AitherRuntime`                                                                                                            | Manages lifecycle, capabilities, Aitherons, and persistence operations.                |
| `Aitheron`                                                                                                                 | Resident conversation handle with chat, streaming, explicit memory writes, history clear, and close methods.   |
| `ChatStream`                                                                                                               | Async iterator for incremental chat events.                                            |
| `AitherError`                                                                                                              | Normalized provider/native-operation error with a `code` property.                     |
| `NapiAdapter`                                                                                                              | Default adapter that connects JavaScript to the native Shim.                           |
| `AitheronConfiguration`, `AitheronCompactionConfiguration`, `AitheronMemoryConfiguration`, `ContextUsageSnapshot`, `ObservabilityConfiguration`, `ObservabilityEvent`, `UsageSnapshot`, `PersistenceStatus`, `PersistenceRetryResult`, `ChatMessage`, `ChatResponse`, `Embedding`, `Document`, `VectorSearchResult` | TypeScript contracts for inputs and results.                                           |

The `AitherRuntime` methods are grouped by capability:

| Capability  | Methods                                                                                        |
| ----------- | ---------------------------------------------------------------------------------------------- |
| Lifecycle   | `start()`, `stop()`, `close()`, and read-only `status`                                         |
| Chat        | `chat(messages, options)` and `chatStream(messages, options, streamOptions)`                   |
| Embeddings  | `embed(input)` and `embedMany(inputs)`                                                         |
| Retrieval   | `indexDocuments(documents)`, `deleteDocuments(ids)`, `retrieve(query, options)`, `embeddingIndexStatus(options)`, `reindexEmbeddings(options)`, and `pruneTombstones(options)`            |
| Persistence | `persistenceStatus()` and `retryPersistence(options)`                                          |
| Aitherons   | `createAitheron(configuration)` and `deleteAitheronSession(sessionId)`                         |
| Extensions  | `loadExtension(...)`, `loadExtensions(...)`, `extensionCapabilities()`, and invocation methods |
| Observability | `onEvent(handler)`, `pollObservabilityEvents()`, and `usageSnapshot()` |

`RuntimeHostConfiguration` accepts independent `chat`, `embedding`,
`vector_store`, and `session_store` provider configurations, plus Runtime
options such as `timeout`, `total_timeout`, `concurrency`,
`limits.max_memory_bytes`, `limits.max_instructions_per_call`,
`max_tool_steps`, and `max_tool_result_bytes`. The host
selects the provider and model; the SDK does not bundle model weights or start
a model server. See the
[public API and SDK contract](https://github.com/watashi-00/Aither/blob/main/docs/sdk-contract.md)
and [retrieval guide](https://github.com/watashi-00/Aither/blob/main/docs/retrieval.md)
for shared semantics.

## Create and use a Runtime

Runtime operations are asynchronous. Create the Runtime, start it before
calling capabilities, and always close it to release native resources:

```js
import { createRuntime } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" },
  embedding: { provider: "ollama", model: "nomic-embed-text:latest" },
  vector_store: { provider: "memory", max_documents: 1000 },
  timeout: 90,
});

try {
  await runtime.start();

  const response = await runtime.chat([
    { role: "user", content: "What is Aither?" },
  ]);
  console.log(response.message.content);

  const embedding = await runtime.embed("Aither is an embeddable AI runtime.");
  console.log(`${embedding.model}: ${embedding.vector.length} dimensions`);
} finally {
  await runtime.close();
}
```

The same declarations can be used from TypeScript:

```ts
import { createRuntime, type ChatMessage } from "@aither-runtime/sdk-js";

async function ask() {
  const messages: ChatMessage[] = [
    { role: "user", content: "What is Aither?" },
  ];
  const runtime = await createRuntime({
    chat: { provider: "ollama", model: "llama3.2:latest" },
  });

  try {
    await runtime.start();
    return await runtime.chat(messages);
  } finally {
    await runtime.close();
  }
}

console.log((await ask()).message.content);
```

The provider names and models above are examples; configure providers that are
available to the host. Chat is stateless: each call receives the conversation
messages it should use. It does not create or retain an Aitheron conversation.

`chat(messages, options, { signal })` and
`aitheron.chat(message, options, { signal })` accept an `AbortSignal`, like
streaming. Aborting interrupts the in-flight provider request (the provider
socket is closed), interrupts retry backoff, and rejects with an
`AbortError`; a cancelled call is never retried and never falls back to
another provider, and a cancelled Aitheron turn is not committed to history.
An already-aborted signal rejects before the provider is called. Closing the
Runtime, or `stop({ mode: "cancel" })`, also cancels in-flight chats.
`embed`, `embedMany`, `indexDocuments`, `deleteDocuments`, `retrieve`,
`embeddingIndexStatus`, `reindexEmbeddings`, and Aitheron `remember` accept
the same optional signal, with the same semantics; indexing and reindexing
are not atomic across batches, so batches already persisted stay persisted
when a later batch is aborted. A host tool that is already executing cannot
be interrupted.

Application-owned tools can be registered separately from the host
configuration:

```js
const runtime = await createRuntime(
  {
    chat: { provider: "ollama", model: "llama3.2:latest" },
  },
  {
    tools: [
      {
        name: "get_order",
        description: "Look up an application order",
        inputSchema: {
          type: "object",
          properties: { id: { type: "string" } },
          required: ["id"],
        },
        timeoutMs: 5000,
        async handler({ id }) {
          return { status: "paid", id };
        },
      },
    ],
  },
);

await runtime.start();
const response = await runtime.chat([
  { role: "user", content: "Look up order order-42" },
]);
```

Host handlers return JSON-compatible values; returning `undefined` is a void
tool result. Throw an object or `Error` with `code` and `message` to return a
structured tool failure to the model. A result that is not JSON-serializable
(for example a `BigInt`, a function, or a circular object) also becomes a
structured `invalid_tool_result` failure instead of aborting the chat.
`runtime.chatStream(...)` dispatches the same registered handlers while keeping
the public stream events as `delta`, `reasoning_delta`, and `completed`.

The tool loop is bounded by `max_tool_steps` (default 8, maximum 65536)
tool executions per chat and `max_tool_result_bytes` (default 65536,
maximum 16777216) bytes per tool result sent back to the provider. Set
them in the host configuration for longer loops or larger results;
longer results are truncated to the byte limit, and a chat that requests
another tool after the step limit fails with `max_steps_exceeded` as the
`AitherError` code.
Invalid values are rejected by `createRuntime`.

For multi-step tool use, `runtime.runAgent(messages, options)` runs a bounded
agent loop owned by the Runtime and resolves with a typed result instead of
throwing for provider, tool, approval, budget, or deadline stops:

```js
const result = await runtime.runAgent(
  [{ role: "user", content: "Check order order-42 and refund it if unpaid" }],
  {
    maxSteps: 6,
    maxToolCalls: 10,
    maxTotalTokens: 20000,
    maxDurationMs: 30000,
    approval: {
      tools: ["refund_order"],
      timeoutMs: 15000,
      handler: async ({ name, arguments: args }) =>
        confirmWithUser(name, args),
    },
    toolRetries: { get_order: 2 },
    onEvent: (event) => renderProgress(event),
  },
);
if (result.stopReason === "completed") {
  console.log(result.response.message.content);
} else {
  console.log(result.stopReason, result.error.code, result.error.message);
}
```

One step is one provider call. Tool calls in one assistant message run as a
batch: approvals are decided before anything in the batch executes, host
handlers run in parallel, and tool results reach the model in the original
call order. A denied or timed-out approval, or a batch that does not fit
`maxToolCalls`, executes nothing. `toolRetries` retries execution failures
per tool; enable it only for idempotent tools. `step_started` is delivered
before the provider call it names, and a throwing `onEvent` observer never
fails the run or destroys its terminal result. `runtime.agentStream(...)`
exposes the same run as an async iterable of step events, and
`aitheron.run(message, options)` / `aitheron.agentStream(...)` run the loop
for a resident Aitheron, committing history only when the run completes.

Enable `aitherons_enabled` to create resident conversations. When a
`session_store` is configured, supply a stable `sessionId`; closing the
Aitheron releases the resident handle but does not delete its persisted
session. Delete a session only after its Aitheron has been closed:

```js
const aitheron = await runtime.createAitheron({
  name: "support",
  instructions: "Answer from the conversation context.",
  sessionId: "support-session-1",
});

try {
  const response = await aitheron.chat({
    role: "user",
    content: "Remember that I prefer concise answers.",
  });
  console.log(response.message.content);
} finally {
  await aitheron.close();
}

await runtime.deleteAitheronSession("support-session-1");
```

`aitheron.chatStream(...)` returns the same async-iterable event type as
`runtime.chatStream(...)`. Closing an Aitheron closes its active streams before
destroying its resident handle. `persistenceStatus()` reports typed `PersistenceStatus` values keyed by
store capability, including the optional `last_error` diagnostic, while
`retryPersistence({ force })` retries pending writes and returns typed
`PersistenceRetryResult` values.

## Per-Aitheron provider and tool policy

By default, all Aitherons share the Runtime-level chat provider and the global
tool allowlist. You can configure per-Aitheron policy to give different
Aitherons different providers, provider options, or allowed tool subsets:

```js
const runtime = await createRuntime(
  {
    chat: { provider: "ollama", model: "llama3.2:latest" },
    chat_providers: {
      "custom-provider": { provider: "ollama", model: "llama3.2:1b" },
    },
    aitherons_enabled: true,
  },
  {
    tools: [
      {
        name: "get_order",
        inputSchema: { type: "object", properties: { id: { type: "string" } } },
        handler: async ({ id }) => ({ status: "paid", id }),
      },
    ],
  },
);

await runtime.start();

// This Aitheron uses the default provider and can call get_order
const defaultAgent = await runtime.createAitheron({
  name: "default-agent",
  instructions: "You are a helpful assistant.",
});

// This Aitheron uses a different named provider and is restricted to a
// subset of tools
const restrictedAgent = await runtime.createAitheron({
  name: "restricted-agent",
  instructions: "You are a restricted assistant.",
  provider: "custom-provider",
  providerOptions: { temperature: 0.3 },
  tools: ["get_order"],
});
```

The `provider` must name a chat provider declared in `chat_providers`; an
unknown name fails Aitheron creation. Tools listed in
`tools` must be registered and allowed at the Runtime level; the Aitheron can
only use the intersection of its allowed tools and the globally allowed tools.

`providerOptions` are merged over the Runtime-level provider options for that
Aitheron's chat calls.

### Context budget

An Aitheron can optionally declare a `contextBudget` (an integer token limit).
Before sending a turn, the Runtime counts the messages and trims the oldest
ones when the count exceeds the budget, always preserving the first system
message and tool-call/tool-result pairs (it never cuts in the middle of a
pair). Token usage is accumulated across turns from the provider's
`prompt_tokens`/`completion_tokens` when present, otherwise from the counted
estimate.

How tokens are counted is configurable with `tokenCounter`, per Aitheron or
as a Runtime-level default (`token_counter` in the host configuration). A
counter is either the name of a counter registered in the Runtime, for
example by a Lua extension wrapping a model tokenizer, or a fixed
bytes-per-token ratio. Without a counter, the Runtime estimates roughly
1 token per 4 ASCII bytes and 1 token per non-ASCII character.

```js
const budgetAgent = await runtime.createAitheron({
  name: "budget-agent",
  instructions: "You are a concise assistant.",
  contextBudget: 32000,
  tokenCounter: "acme-tokenizer", // or { bytesPerToken: 3 }
});
```

Read the current limit through `aitheron.contextBudget`, the accumulated
usage through `aitheron.contextUsage()`, and the full snapshot, including
recorded token counter failures, through `aitheron.contextUsageSnapshot()`.
Omit `contextBudget` to retain unlimited history. See the
[context budget guide](../../docs/context-budget.md).

### History compaction and long-term memory

An Aitheron can opt in to history compaction with the `compaction` field:
when a turn crosses the context budget, older turns are replaced by a
summary block while the most recent turns stay verbatim. Declaring the
policy enables it unless `enabled: false` is set, and enabled compaction
requires a `contextBudget`. Summarization is `"provider"` by default (the
Aitheron's own chat provider, with a deterministic fallback),
`"deterministic"` for a local extractive summary with no provider call,
or `"off"` to drop older turns without a summary.

Long-term memory is declared with the `memory` field and backed by the
Runtime VectorStore. Enabled memory requires a stable `sessionId` (the
memory namespace), a VectorStore with metadata filter support, and an
embedding provider; missing prerequisites fail Aitheron creation. Memory
is only ever written explicitly through `aitheron.remember(text)`, which
resolves to the deterministic document ID; chat turns are never
remembered silently. With `writePolicy: "off"`, writes are refused while
retrieval of previously written facts still works. Relevant facts are
retrieved before each turn, always inside the Aitheron's own namespace.

```js
const supportAgent = await runtime.createAitheron({
  name: "support-agent",
  instructions: "You are a support agent.",
  sessionId: "user-42",
  contextBudget: 32000,
  compaction: { summarization: "deterministic", keepRecentTurns: 4 },
  memory: { writePolicy: "explicit", retrieveLimit: 5 },
});

const documentId = await supportAgent.remember(
  "The customer deploys on Friday afternoons");
```

The context usage snapshot also carries the normalized `compaction` and
`memory` configuration (absent when not declared), `compaction_stats`,
`memory_stats`, and the bounded `context_events` list. See the
[context budget guide](../../docs/context-budget.md).

`embedMany(inputs)` returns embeddings in input order. It uses a provider's
batch operation when available and otherwise embeds each input sequentially.
An empty list returns an empty list; a failed item rejects the whole operation.
Indexing and retrieval require both an embedding provider and a VectorStore.
Add these calls inside the `try` block of the running Runtime example above:

```js
await runtime.indexDocuments(
  [
    {
      id: "intro",
      text: "Aither is an embeddable AI runtime.",
      metadata: { source: "guide", tenant: "acme" },
    },
  ],
  {
    // Optional: split long documents into chunks (max_chars is in bytes).
    // Chunked indexing requires a VectorStore with delete_matching support.
    chunking: { max_chars: 1000, overlap_chars: 100 },
  },
);

const matches = await runtime.retrieve("What is Aither?", {
  limit: 3,
  // Optional metadata equality filter; stores without filter support
  // fail explicitly instead of ignoring it.
  filter: { tenant: "acme" },
  // Optional inclusive minimum score in the store's own scale;
  // unknown retrieve options are rejected, never ignored.
  min_score: 0.5,
});
for (const match of matches) {
  console.log(match.score, match.document.id, match.document.text);
}
```

The built-in `memory` VectorStore is volatile and loses its data when the
Runtime closes. Search scores are defined by the selected store; use result
ordering rather than comparing score values across providers. Deletes record
a timestamped tombstone so a source migration rerun skips IDs deleted only
from the target; tombstones prune automatically on writes past the store
`tombstone_retention_seconds` window (default 30 days), and
`pruneTombstones(options)` runs the prune explicitly, backfilling a deletion
time onto tombstones recorded before timestamps existed.

## Streaming chat

`chatStream(messages, options, { signal })` returns an async iterator. It
produces `delta` events (and distinct `reasoning_delta` events when the
provider streams reasoning, never rendered as visible text) and then a
`completed` event containing the normalized response. Message content may
be a plain string or typed `ContentPart[]` (text, image, audio, reasoning);
`contentParts(message)` and `textContent(message)` read either form. An `AbortSignal`, stream cancellation, early iterator exit, or
Runtime shutdown requests cancellation and releases stream resources:

Use this inside the `try` block of a started Runtime, before closing it:

```js
const controller = new AbortController();
const stream = await runtime.chatStream(
  [{ role: "user", content: "Explain embeddings." }],
  {},
  { signal: controller.signal },
);

for await (const event of stream) {
  if (event.type === "delta") {
    process.stdout.write(event.content);
  } else if (event.type === "completed") {
    console.log(`\nModel: ${event.response.model}`);
  }
}
```

The first options object is passed to the chat provider; the third argument
contains stream controls. Aborting the signal while the stream is still
opening (waiting for provider response headers) also interrupts the
provider request and rejects with an `AbortError`. Provider support for
streaming and prompt cancellation depends on the configured provider and
transport; a custom Lua provider that ignores cancellation stops at the
next step boundary, where its late result is discarded with an explicit
cancelled or timeout error instead of being delivered.

### Cross-provider chat options

The Runtime validates a small provider-neutral option set against each
provider's declared support. Passing a neutral option a provider does not
support fails explicitly rather than being silently ignored:

| Option              | Ollama | OpenAI | Anthropic             | OpenAI-compatible     |
| ------------------- | ------ | ------ | --------------------- | --------------------- |
| `temperature`       | Yes    | Yes    | No                    | Yes                   |
| `top_p`             | Yes    | Yes    | No                    | Yes                   |
| `max_output_tokens` | No     | Yes    | Yes (as `max_tokens`) | Yes (as `max_tokens`) |
| `seed`              | Yes    | No     | No                    | Yes                   |
| `stop`              | Yes    | No     | No                    | Yes                   |

On Anthropic and OpenAI-compatible, `max_output_tokens` and the
provider-specific `max_tokens` name the same field: pass one, or the same
value for both; differing values fail explicitly. Provider-specific
options continue to live under the `options` key, e.g.
`{ options: { num_ctx: 4096 } }` for Ollama generation options.

### Retry policy

Transient provider failures (HTTP 429, 503, transport timeouts, and busy
errors) are retried with bounded exponential backoff when
`retry_max_attempts` is greater than 1:

| Option               | Type   | Default | Notes                                |
| -------------------- | ------ | ------- | ------------------------------------ |
| `retry_max_attempts` | number | 1       | Maximum attempts including the first |
| `retry_base_delay`   | number | 1.0     | Base delay in seconds                |
| `retry_max_delay`    | number | 30.0    | Maximum delay in seconds             |

`Retry-After` is honored when the provider returns it, and all retries remain
within `total_timeout`. Streaming retries only before the first delta; an
already-executed tool is never retried. Attempt count is included in final
diagnostics.

## Testing with the fake provider

`fakeProvider(script)` builds a deterministic, zero-network chat provider
configuration — scripted responses, tool calls, streaming deltas, errors,
and latency — and `replayProvider(fixturePath)` replays a recorded
conversation byte-identically. Record one by adding
`record: { path: "conversation.json" }` to a real provider configuration;
secrets are redacted on record. See the
[testing guide](../../docs/testing.md).

```js
import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: fakeProvider([{ content: "hello from the fake provider" }])
});
```

## Async host tools and storage operations

When concurrency is configured, the Runtime accepts asynchronous host-tool and
storage-adapter operations through bounded request/result paths. Native worker
threads perform the work and report results back to the owner thread; Lua state
is never accessed from a worker.

Enable concurrency in the Runtime host configuration:

```js
import { createRuntime } from "@aither-runtime/sdk-js";

const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" },
  concurrency: {
    max_in_flight: 4,
    max_queued: 8,
    worker_count: 4,
    max_pending_events: 65536,
  },
  timeout: 90,
});

try {
  await runtime.start();

  const id = await runtime.submitAsyncTool({
    name: "slow_host_tool",
    arguments: { order: "order-42" },
    timeoutMs: 5000,
  });

  // The host performs slow I/O elsewhere and delivers a terminal result:
  const accepted = await runtime.completeAsyncTool(
    id,
    { status: "paid" },
    null,
  );

  const results = await runtime.pollAsyncTools();
  for (const result of results) {
    console.log(`${result.id}: ${result.state}`);
  }
} finally {
  await runtime.close();
}
```

Operations reject submissions that exceed the `max_pending_events` bound with
`EVENT_BUFFER_FULL`. Each accepted operation reaches exactly one terminal state:
`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`. A subsequent completion or
cancellation for the same id is rejected.

`close()` rejects while pending async operations remain. Complete or cancel
pending operations before closing:

```js
const cancelled = await runtime.cancelAsyncTool(id);
await runtime.pollAsyncTools();
await runtime.close(); // OK after pending operations reach a terminal state
```

Storage adapters use the same path:

```js
const storageId = await runtime.submitAsyncStorage({
  capability: "session_store",
  operation: "get",
  arguments: { session_id: "sess-1" },
  timeoutMs: 5000,
});
```

### Stopping the Runtime

`runtime.stop()` supports a bounded drain/cancel contract:

| Option    | Type                  | Default   | Notes                                                                                                           |
| --------- | --------------------- | --------- | --------------------------------------------------------------------------------------------------------------- |
| `mode`    | `"drain" \| "cancel"` | `"drain"` | `"drain"` lets in-flight executions complete and cancels queued work; `"cancel"` cancels everything immediately |
| `timeout` | number                | none      | Seconds; when the deadline expires the Runtime stops anyway, cancelling remaining in-flight work                |

In both modes every accepted execution receives exactly one terminal result
(`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`). Cleanup is idempotent:
stopping an already-stopped Runtime is a no-op.

```js
// Drain: let active work finish, cancel queued work
await runtime.stop({ mode: "drain", timeout: 30 });

// Cancel: stop immediately, canceling everything
await runtime.stop({ mode: "cancel" });
```

`timeoutMs` defaults to 30 seconds when omitted. Per-operation deadlines are
enforced by the scheduler; `stop()` / `close()` refuses to stop while any
operation is still pending. Complete storage operations with
`completeAsyncTool(storageId, result, failure)` as shown above.

See the [public API and SDK contract](../../docs/sdk-contract.md) for the
cross-language async contract.

## Observability, usage, and cost

Every completed provider call, tool call, retrieval, embedding, agent step,
and agent run produces a structured event with trace and span correlation,
duration, outcome, and provider-reported token usage. Payloads are redacted
by default; prompt and tool content is never exported unless the host opts
in. Register a handler at creation or later, or poll the bounded buffer:

```js
const runtime = await createRuntime({
  chat: { provider: "ollama", model: "llama3.2:latest" },
  observability: {
    max_events: 1024,
    prices: {
      currency: "USD",
      models: [{
        provider: "ollama",
        model: "llama3.2:latest",
        prompt_per_million: 0,
        completion_per_million: 0
      }]
    }
  }
}, {
  onEvent: (event) => exporter.send(event)
});
await runtime.start();
await runtime.chat([{ role: "user", content: "Hello" }]);
const usage = await runtime.usageSnapshot();
console.log(usage.totals.total_tokens, usage.totals.cost);
```

The SDK drains the Runtime buffer after each operation and delivers events
in emission order; a throwing handler never fails the operation. Without a
handler, `pollObservabilityEvents()` returns `{ events, dropped }`, where
`dropped` counts bounded-buffer overflow since the last drain. Cost is
estimated only from the host price table and is absent, not zero, when no
table priced the call. See the
[observability guide](../../docs/observability.md) for the event schema and
an OpenTelemetry exporter example.

## Lifecycle and errors

`AitherRuntime.create(configuration, { adapter })` creates a Runtime with a
custom adapter. The convenience `createRuntime(configuration, options)` uses
`NapiAdapter` unless `options.adapter` is supplied. Call `start()` before
operations. `stop()` stops a running Runtime but retains its native handle;
`close()` stops it if necessary and destroys the handle. A closed Runtime
cannot be restarted.

Operations on one Runtime are serialized across the native boundary. Create
separate Runtime instances when independent native execution is required.
`status` reports `created`, `starting`, `running`, `stopping`, `stopped`, or
`closed`.

Provider and native-operation failures reject as `AitherError` values with a
structured `code` from the closed `AitherErrorCode` registry, plus its
`category`, `retryable` flag, and the original wire string as `rawCode`.
Branch on `code` or `category`, never on message text. A provider connection failure names the configured provider host and
the next step, for example `Could not connect to provider ollama at
127.0.0.1:11434. Check that the provider is running and reachable, and that
base_url in the host configuration points at it, then retry.` JavaScript-side
lifecycle and argument checks can reject with standard
`Error` or `TypeError` values. A stream aborted through its signal rejects with
an `AbortError` whose code is `ABORT_ERR`. Errors are not converted into empty
results.

The SDK also exposes `loadExtension`, `loadExtensions`,
`extensionInterface`, `extensionCapabilities`, and the named escape
hatches `invokeUndeclaredExtensionOperation` and
`invokeUndeclaredExtensionCapabilityOperation` for operations without a
declaration. Declared functions only run through `extensionInterface`;
the escape hatches and the generic `invoke` reject them. Extensions are
trusted Lua code, not sandboxed;
only load code from sources the host trusts. See the
[extensions guide](https://github.com/watashi-00/Aither/blob/main/docs/extensions.md).

The current JavaScript SDK is for the embedded Runtime. It does not launch a
standalone service or provide an HTTP service client. The typed Java SDK
documents those separate deployment and client surfaces.

## Runtime and native adapter support

The SDK supports Node.js 22 or newer, Bun, and Deno 2.x on Linux and Windows
x86_64, using the same Node-API addon. On Windows, the addon delay-loads
`node.exe` and resolves Node-API symbols from the host process. Node.js 22 or
newer is required to build the addon; CI validates Node.js 22/24, Bun, and
Deno 2.x.

The npm distribution consists of five packages:

- `@aither-runtime/sdk-js`: shared JavaScript and TypeScript API, bridge,
  and Lua runtime sources.
- `@aither-runtime/sdk-js-linux-x64`: Linux x64 native binaries and Lua
  native modules.
- `@aither-runtime/sdk-js-linux-arm64`: Linux ARM64 native binaries and Lua
  native modules.
- `@aither-runtime/sdk-js-darwin-arm64`: macOS arm64 native binaries and Lua
  native modules.
- `@aither-runtime/sdk-js-win32-x64`: Windows x64 native binaries and Lua
  native modules.

The main package declares the platform packages as optional dependencies.
npm automatically selects the package matching the current operating system
and architecture. Applications do not need to install the platform package
manually.

Run the Deno tests from this directory with the native permissions required by
the addon:

```bash
deno test --no-check --allow-ffi --allow-read --allow-env tests
```

`NapiAdapter` looks for the addon in this order:

1. `nativeAddonPath` passed to `createRuntime`.
2. The `AITHER_NODE_ADDON` environment variable.
3. The prebuilt addon in the installed platform package, or the corresponding
   local `platforms/<platform>/prebuilds/` directory during development.
4. `build/native/aither_napi.node` in the repository, for development.

An explicitly configured `nativeAddonPath` or `AITHER_NODE_ADDON` that does
not exist, or is not a file, fails immediately naming the path instead of
falling through to the next candidate. Native adapter options passed to
`createRuntime` configure the built-in Node-API adapter, so combining them
with a supplied `adapter` fails naming the options instead of silently
ignoring them; pass them to `new NapiAdapter(...)` and supply that adapter
instead.

Its other path options are `bootstrapPath`, `runtimeSourcePath`, `luaPath`,
`luaCPath`, and `luaNativePath`. In an installed package, the adapter uses the
bundled `runtime/src/` Lua sources and the platform package's native Lua
modules. When used from the repository, it falls back to `src/` and
`build/native/lua/`.

On Windows, the adapter adds the selected native bundle directory to the
process DLL search path so its bundled Lua and OpenSSL dependencies resolve
without a separately configured `PATH`.

## Build from source

The following native build tools are for SDK contributors. Applications
installing the npm package do not need them.

The native project requires Lua 5.5 development files, OpenSSL 1.1.1 or newer,
CMake 3.20 or newer, and a C toolchain. The build script uses `node-gyp` to
obtain headers for the active Node.js version. On Windows, use the matching
`node.lib` and Visual Studio C++ tools.

### Linux

From the repository root, install the system tools and prepare the Lua runtime:

```bash
sudo apt-get install build-essential cmake ninja-build libssl-dev
bash native/scripts/setup_lua_linux.sh
cmake -S native -B build/native -G Ninja \
  -DBUILD_TESTING=OFF \
  -DLUA_INCLUDE_DIR:PATH="$PWD/native/.deps/lua-5.5.1/include" \
  -DLUA_LIBRARIES:FILEPATH="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0"
```

Then install the SDK development dependencies and build/test the addon:

```bash
cd sdks/aither-js
npm ci
npm run build:native
cmake --build ../../build/native --target aither_transport_native aither_fs_native
export LD_LIBRARY_PATH="$PWD/../../build/native:$PWD/../../native/.deps/lua-5.5.1${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
npm run test:all
```

`npm run build:native` builds the `.node` addon. The CMake command builds the
Lua filesystem and transport modules used by the embedded Runtime.

### Windows

Use a Visual Studio Developer PowerShell with the x64 C++ tools, CMake, and
Ninja on `PATH`. The Lua setup script builds `lua55.dll` and `lua.exe` from
the pinned project fork. Bootstrap vcpkg with OpenSSL:

```powershell
$env:VCPKG_ROOT = Join-Path $PWD "native\.deps\vcpkg"
if (-not (Test-Path (Join-Path $env:VCPKG_ROOT ".git"))) {
  git clone https://github.com/microsoft/vcpkg.git $env:VCPKG_ROOT
  if ($LASTEXITCODE -ne 0) {
    throw "Could not clone vcpkg."
  }
}
git -C $env:VCPKG_ROOT checkout 0e54c56a29db185d784a3afeb864b8ca822c1866
if ($LASTEXITCODE -ne 0) {
  throw "Could not check out the pinned vcpkg revision."
}
& (Join-Path $env:VCPKG_ROOT "bootstrap-vcpkg.bat") -disableMetrics
if ($LASTEXITCODE -ne 0) {
  throw "Could not bootstrap vcpkg."
}
& (Join-Path $env:VCPKG_ROOT "vcpkg.exe") install openssl:x64-windows
if ($LASTEXITCODE -ne 0) {
  throw "Could not install OpenSSL for Windows."
}
.\native\scripts\setup_lua_dev.ps1

$luaInclude = Join-Path $PWD "native\.deps\lua-5.5.1\include"
$luaLibrary = Join-Path $PWD "native\.deps\lua-5.5.1\lua55.lib"
cmake -S native -B build/native -G Ninja `
  -DCMAKE_C_COMPILER=cl `
  "-DCMAKE_TOOLCHAIN_FILE=$env:VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" `
  -DVCPKG_TARGET_TRIPLET=x64-windows `
  -DBUILD_TESTING=OFF `
  "-DLUA_INCLUDE_DIR:PATH=$luaInclude" `
  "-DLUA_LIBRARY:FILEPATH=$luaLibrary"
```

Then build and run the SDK checks:

```powershell
Set-Location sdks\aither-js
$repoRoot = (Resolve-Path ..\..).Path
npm ci
npm run build:native
cmake --build ..\..\build\native --target aither_transport_native aither_fs_native
npm run test:all
```

`build:native` produces `build/native/aither_napi.node`. The Windows test
process uses the native adapter's DLL search-path setup for `build/native`.

## Test with supported JavaScript runtimes

`npm run test:all` type-checks the public declarations and runs the test suite
with Node.js. The same tests can be run with Bun after building the addon:

```bash
bun test
```
