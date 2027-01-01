# Public API and SDK contract

This document defines Aither's public API surfaces and compatibility policy.
It describes current 0.x behavior and the compatibility guarantees intended
from 1.0; it does not promise backward compatibility for 0.x.

## Public surfaces

| Surface | Current contract |
| --- | --- |
| Lua Runtime | `require("aither").new(config)` creates the shared Runtime. Its documented API covers lifecycle, chat and streaming, embeddings, retrieval and indexing, persistence status, extensions, and opt-in Aitherons. |
| Native C Shim | `native/include/aither/shim.h` defines a generic host boundary, not a second typed SDK. It currently reports `AITHER_SHIM_ABI_VERSION` 1. |
| Java SDK | `io.aither.sdk.*` provides typed embedded-Runtime APIs, including session persistence, document deletion, and lifecycle inspection. `io.aither.sdk.internal.*` is implementation detail. The optional `aither-service-client` artifact provides `AitherClient`, service health/readiness checks, and persistence status. |
| JavaScript/TypeScript SDK | `sdks/aither-js` provides a typed embedded-Runtime API and async-iterable chat streams. Its capability inventory is in the [JavaScript SDK guide](../sdks/aither-js/README.md). |
| Standalone HTTP service | A narrower `/v1` API for health, stateless text chat, embeddings, indexing, deletion, retrieval, metrics, and persistence status. Chat is available when the host configures a worker-transport-capable provider. |
| Lua extensions | Extension manifests declare their own `version`, the targeted `aither_version`, and an integer `compatibility` level; the current Runtime compatibility level is 1. |

These are separate compatibility surfaces. A version for one surface does not
implicitly version or guarantee another. The HTTP service's local-only network
and authentication behavior is documented in [service.md](service.md); the
extension contract is in [extensions.md](extensions.md).

## Current capability coverage

| Capability | Lua Runtime | Native C Shim | Java typed API | JavaScript typed API | Extension access | Standalone HTTP |
| --- | --- | --- | --- | --- | --- | --- |
| Chat and streaming | Yes; pull-based | Generic Runtime dispatch | Yes; pull-based | Yes; async iterable | Uses documented Lua Runtime methods when the Runtime is running; no automatic event broadcast | Stateless chat with typed content, named operator tools, and structured output; JSON and SSE |
| Agent loop | Yes; `run_agent` and pull-based `agent_stream`, per Aitheron or stateless | Generic Runtime dispatch | Yes; `runAgent`/`agentStream` and Aitheron `run`/`agentStream` | Yes; `runAgent`/`agentStream` and Aitheron `run`/`agentStream` | Uses documented Lua Runtime methods when the Runtime is running | Stateless `POST /v1/agent/run` over operator-allowlisted Lua tools; no Aitheron, approval, host dispatch, transcript, or agent stream |
| Embeddings and batches | Yes | Generic Runtime dispatch | Yes | Yes | Calls documented Runtime methods | Yes |
| Indexing and retrieval | Yes, including chunking, metadata filters, `min_score`, and delete when the store supports it | Generic Runtime dispatch | Index (with chunking options), retrieve (typed `RetrieveOptions` with metadata filter and `minScore`), and delete | Index (with chunking options), retrieve (with metadata filter and `min_score`), and delete | Calls documented Runtime methods | Index (with chunking options), retrieve (with metadata filter and `min_score`), and delete |
| Aitherons and sessions | Aitherons plus an independent SessionStore | Generic Runtime dispatch | Resident Aitherons, typed SessionStore configuration, and session deletion | Typed Aitheron lifecycle and session operations | Calls documented Runtime methods | Not exposed |
| Context budget token counting | Function, registered-name, or fixed-ratio counter, per Runtime or per Aitheron | Generic Runtime dispatch | Named or fixed-ratio `TokenCounter`, per Runtime or per Aitheron | Named or fixed-ratio `tokenCounter`, per Runtime or per Aitheron | Registers named counters before start | Not exposed |
| History compaction and long-term memory | Yes; per-Aitheron `compaction` and `memory` config, `aitheron_remember`, accounting in the context usage snapshot | Generic Runtime dispatch | Yes; `AitheronCompactionConfig` and `AitheronMemoryConfig` on `AitheronConfig`, `Aitheron.remember`, accounting in `contextUsageSnapshot()` | Yes; `compaction` and `memory` on `AitheronConfiguration`, `remember`, accounting in `contextUsageSnapshot()` | Calls documented Runtime methods | Not exposed |
| Persistence status | Pending and failed write status, plus retry | Generic Runtime dispatch | Typed status records and retry results | Typed status and retry result records | Calls documented Runtime methods | Status route and admin-scoped retry route |
| Extensions | Load, read declaration documents, inspect capabilities, and invoke operations | Generic Runtime dispatch | Load, read declaration documents, and invoke operations | Load, read declaration documents, and invoke operations | Declared operations and capabilities are invocable through the Runtime | No extension invocation route |
| Testing tooling | Fake provider, record/replay, and eval harness | Generic Runtime dispatch | `io.aither.sdk.testing.FakeProvider` configuration helper | `fakeProvider` / `replayProvider` configuration helpers | Uses documented Lua Runtime methods | Not exposed; the fake provider has no worker transport |

The standalone HTTP routes for these operations are `POST /v1/chat`,
`POST /v1/chat/stream`, `POST /v1/agent/run`, `POST /v1/embeddings`,
`POST /v1/documents/index`, `POST /v1/documents/delete`,
`POST /v1/documents/embedding-index-status`, `POST /v1/documents/reindex`,
`POST /v1/documents/prune-tombstones`, `POST /v1/retrieve`,
`GET /v1/persistence`, and `POST /v1/persistence/retry`. Health and
metrics endpoints are operational routes;
their request and response details are in [service.md](service.md).

Bindings may expose different subsets of the capabilities in the table, but
must preserve the documented semantics of each operation they expose. Java's
generic `AitherRuntime.invoke(...)` is an advanced escape hatch; it does not
make an otherwise undocumented method part of the supported typed API.
The C Shim's generic dispatch has the same limitation. Extension access is
described separately in the [extension guide](extensions.md); it is not an
additional sandbox or permission boundary.

## Events, callbacks, and hooks

These are separate mechanisms, and availability differs by surface:

| Mechanism | Lua Runtime | Java SDK | JavaScript SDK | Extension access | Standalone HTTP |
| --- | --- | --- | --- | --- | --- |
| Extension lifecycle | Not applicable | Not applicable | Not applicable | `initialize`, `start`, and `shutdown` callbacks | Not exposed |
| Provider/tool hooks | `before_provider`, `after_provider`, `before_tool`, `after_tool` | Not in the typed API | Not in the typed API | Register hooks before Runtime start | Not exposed |
| Chat stream | `delta`, `reasoning_delta`, optional tool-call events, and `completed` | `delta`, `reasoning_delta`, and `completed` | `delta`, `reasoning_delta`, and `completed` | An extension can use the Lua Runtime stream API; events are not broadcast to every extension | `delta`, tool lifecycle (`tool_call_started`/`tool_call_finished` without arguments or results), and `completed`; reasoning is not forwarded |
| Agent stream | `step_started`, `step_completed`, tool-call events, `approval_requested`, `tool_calls_requested`, and terminal `completed` or `stopped` | Step, tool lifecycle, approval, and terminal events; host dispatch is internal | Step, tool lifecycle, approval, and terminal events; host dispatch is internal | An extension can use the Lua Runtime stream API; events are not broadcast to every extension | Not exposed |
| Tool-call event inspection | `Runtime:tool_events()` and Lua stream/scheduled execution events | Through observability `tool` events | Through observability `tool` events | Available through the Runtime method and applicable Lua stream APIs | Not exposed |
| Bounded observability events | `Runtime:use_event(callback)`, `Runtime:poll_events()`, `Runtime:usage_snapshot()` | `onEvent(handler)`, `pollObservabilityEvents()`, `usageSnapshot()` | `onEvent(handler)`, `pollObservabilityEvents()`, `usageSnapshot()` | Register `runtime:use_event` before start, or poll | Not exposed |

Java and JavaScript type `delta`, `reasoning_delta`, and `completed` chat stream events;
observability events are a separate typed surface in both SDKs. A Runtime
event is not automatically a callback to extensions: extensions receive
lifecycle callbacks, register hook callbacks, register an observability
callback before start, or consume events from a specific stream. See the
[extension guide](extensions.md) for callback arguments and lifecycle
constraints, and the [observability guide](observability.md) for the event
schema.

The bounded event drain emits provider, tool, retrieval, embedding, agent
step, agent run, retry, and hook failure events with trace and span
correlation, duration, outcome, provider-reported token usage, and cost
estimated from a host-supplied price table. Events never include prompts,
tool arguments, credentials, or response content unless the host opts in
to bounded payloads. The buffer is bounded (`observability.max_events`,
default 1024); overflow drops the oldest events and reports the drop count
on the next drain. Both SDKs drain the buffer after each operation when a
handler is registered, and a throwing handler never fails the operation.
The standalone HTTP service does not expose events or usage snapshots, and
its `/metrics` endpoint keeps only fixed HTTP counters.

## Data and operation semantics

- **Configuration:** the host selects providers and models; Aither does not
  bundle model weights. Lua and Java configure chat, embedding, and storage
  providers independently. Provider-specific options are passed through to
  their providers; a `SessionStore` and `VectorStore` are independent
  capabilities. Java requires a stable `sessionId` when its `SessionStore` is
  configured. Java's upcoming 1.0.0 builder adds `maxInstructionsPerCall` for
  configuring the per-call Lua instruction budget. Both SDKs expose the
  tool-loop limits with the Runtime defaults and bounds: Java through
  `maxToolSteps(...)` (default 8, maximum 65536) and
  `maxToolResultBytes(...)` (default 65536, maximum 16777216), JavaScript
  through the `max_tool_steps` and `max_tool_result_bytes` host
  configuration keys. Option keys beginning with `_aither_` are reserved
  for Runtime internals and rejected by the typed Java option APIs.
- **Chat:** messages use `system`, `user`, `assistant`, or `tool` roles.
  Content is a plain string or an array of provider-neutral typed parts
  (`text`, `image`, `audio`, `reasoning`); audio parts carry wav or mp3
  media types only (`audio/wav`, `audio/x-wav`, `audio/mpeg`,
  `audio/mp3`), and other audio formats fail central validation with
  `invalid_content`. Structured JSON content is
  only valid for tool results. Inline media is bounded at 5 MiB decoded
  per part. Malformed, oversize, and provider-unsupported parts fail
  with the structured codes `invalid_content`, `content_too_large`, and
  `unsupported_content`. The normalized response contains an assistant
  message and model, with finish reason and usage when available;
  text-only responses keep plain string content, while reasoning
  responses keep typed parts so provider state can round-trip tool
  flows. Stateless chat uses only the history supplied for that request.
  See the [provider guide](providers.md#multimodal-and-reasoning-content)
  for the per-provider mapping.
- **Structured output:** a chat request may set `response_format` with
  `type = "json_schema"` and a `schema`. The provider must declare
  `supports_structured_output`; otherwise the call fails before contacting
  it. The validated value is exposed as `parsed` on the normalized result
  in the Lua Runtime and both SDKs; the textual assistant content remains
  available for compatibility. Non-streaming calls retry invalid JSON or
  schema results once by default (`max_repairs`); exhausted repairs fail
  with `invalid_structured_output`. Streaming does not repair: its
  completed event carries `parsed` and `max_repairs` must be zero. The
  standalone HTTP service accepts top-level `response_format` and
  `max_repairs` (at most 8) on chat and agent run, and on chat stream
  with `max_repairs` zero; repairs run as further streaming provider
  calls so the service event loop never blocks on a synchronous call.
- **Cross-provider chat options:** a small provider-neutral option set
  (`temperature`, `top_p`, `max_output_tokens`, `seed`, `stop`) is validated
  against each provider's declared support (`supported_chat_options`).
  Unsupported neutral options fail explicitly rather than being silently
  ignored. Where a provider maps `max_output_tokens` onto its own
  `max_tokens` field (Anthropic, OpenAI-compatible), setting both names
  to different values fails explicitly; the same value for both is
  accepted. Provider-specific generation options live under the `options`
  sub-table; options a provider declares in `top_level_options` (`think`,
  `thinking`, `reasoning`, ...) stay at the top level of the call, in plain
  chat and in the tool loop alike.
- **Provider resilience:** chat and embedding configurations may declare
  ordered `fallbacks`, a per-provider `timeout` budget, and a `resilience`
  policy with bounded retry/jitter, a per-provider circuit breaker, and a
  token-bucket rate limit. Nothing is enabled by default. Fallback happens
  only after retryable failure, an open circuit, or local rate-limit
  rejection; non-retryable failures surface immediately. Streaming retries
  and falls back only before the first delta, and an already-executed tool
  is never retried. Java exposes the same policy through
  `ProviderResilience`; TypeScript through `ProviderResilienceOptions`.
  See the [provider guide](providers.md) for defaults and error fields.
- **HTTP chat:** the service accepts stateless messages with `system`,
  `user`, `assistant`, or `tool` roles, plain-text or typed text, image,
  and audio content, assistant `tool_calls`, and tool results, within
  the service request limits. Reasoning parts, provider/model
  selection, client-defined tool definitions, and internal `_aither_*`
  options are refused explicitly. A top-level `tools` array names Lua
  tools the operator registered and allowlisted; naming one requires
  the `tools` token scope, and no tool is offered when the field is
  absent. Generation options are restricted to the configured
  provider's service allowlist.
- **Embeddings:** a result contains a model name and a dense vector of finite
  numbers. Batch embedding preserves input order, returns an empty list for
  empty input, and fails the whole operation if an item fails. The Runtime
  uses a provider's native batch method when available and otherwise embeds
  inputs sequentially.
- **Retrieval:** documents require non-empty IDs and text and may include
  metadata. Search results preserve adapter ranking order and have finite,
  adapter-defined scores; score scales are not comparable across stores.
  Retrieve options are a closed set (`limit`, `filter`, `min_score` in Lua,
  JavaScript, and HTTP; typed `RetrieveOptions` in Java): unknown options
  fail explicitly instead of being ignored. `min_score` is an inclusive
  threshold in the store's own score scale, pushed into the built-in
  stores' search before the limit; a store that does not declare
  `supports_min_score` fails explicitly, like metadata filters. Hybrid
  search, sparse vectors, reranking, and query expansion are outside the
  1.0 contract and compose host-side or inside a host-supplied adapter;
  see the [retrieval guide](retrieval.md#beyond-dense-retrieval-the-host-extension-point).
  Java's `deleteDocuments` returns the count confirmed by the VectorStore; a
  queued outbox delete returns zero until remote confirmation. Invalid data
  and adapter failures are errors, not empty-result fallbacks. Changing the
  embedding model orphans entries indexed with the old model because search
  filters by model and dimensions; Lua, Java, and JavaScript expose
  `embedding_index_status`/`embeddingIndexStatus` to detect stale entries
  and `reindex_embeddings`/`reindexEmbeddings` to migrate them from stored
  text and metadata, in place or from a source store configuration into a
  new fixed-dimension store, with optional deletion of the stale source
  copies after success. The standalone HTTP service exposes in-place status
  and reindex only, and the Java service client exposes the same two
  operations on either transport, rejecting source options on the service
  transport. Deletes through a built-in store record a timestamped
  tombstone so a source migration rerun skips IDs deleted only from the
  target; tombstones prune automatically on writes past the store
  `tombstone_retention_seconds` window (default 30 days), and Lua, Java,
  JavaScript, and HTTP expose `prune_tombstones`/`pruneTombstones` for the
  explicit prune, which backfills a deletion time onto tombstones recorded
  before timestamps existed instead of dropping them. See the
  [retrieval guide](retrieval.md#changing-the-embedding-model).
- **Persistence:** Java and JavaScript expose typed `PersistenceStatus` and
  `PersistenceRetryResult` values keyed by capability, including the optional
  `last_error` diagnostic (Java: `lastError`). A store appears only when it
  implements the relevant status or retry operation. The Java service client
  returns typed persistence status from either its embedded Runtime or the
  standalone service.
- **Aitherons:** the JavaScript SDK exposes the same explicit resident
  lifecycle operations as the Java Runtime API. A stable `sessionId` is
  required when a SessionStore is configured; destroying an Aitheron does not
  delete its persisted session. An Aitheron may select a named chat provider
  declared in the Runtime `chat_providers` configuration (Java:
  `namedChatProvider(name, configuration)`; JavaScript: the `chat_providers`
  host configuration map); the name resolves to that instance at creation,
  an unknown name fails creation, and an Aitheron without a name uses the
  Runtime-level chat provider. See the
  [provider guide](providers.md#named-chat-providers). Context budget token
  counting is configurable per Runtime and per Aitheron; the Lua Runtime
  accepts a counting function, a registered counter name, or a fixed
  bytes-per-token ratio, and the SDKs expose the named and fixed-ratio
  forms. An Aitheron may also declare history compaction (which
  requires a context budget) and explicit long-term memory backed by
  the Runtime VectorStore (which requires a stable `sessionId`, a
  VectorStore with metadata filter support, and an embedding
  provider); declaring either policy enables it unless explicitly
  disabled. Memory is written only through the explicit `remember`
  call, never silently from chat turns, and both policies report
  configuration, statistics, and recent context events in the context
  usage snapshot. See the [context budget guide](context-budget.md).
- **Agent loop:** `Runtime:run_agent(messages, options)` and
  `Runtime:aitheron_run_agent(id, message, options)` run a bounded
  multi-step tool loop owned by the Runtime; `agent_stream` and
  `aitheron_agent_stream` expose the same run as pull-based step
  events. One step is one provider call (`max_steps`, default 8).
  `max_tool_calls` bounds tool executions including retries and
  defaults to the Runtime `max_tool_steps`; `max_duration_ms` caps the
  run deadline without extending `total_timeout`; `max_total_tokens`
  bounds summed provider-reported usage and fails explicitly when a
  provider does not report usage. Every run ends in a typed stop
  reason (`completed`, `max_steps`, `approval_denied`,
  `tool_budget_exhausted`, `token_budget_exhausted`,
  `deadline_exceeded`, `cancelled`, or `provider_error`) with a
  structured result carrying step and tool counts, the transcript,
  summed usage, and an error code and message when the run did not
  complete; invalid policy still raises before the first provider
  call. All tool calls in one
  assistant message form one batch: approval (`approval.tools`, with
  `approval.timeout_ms`) is decided for the whole batch before
  anything executes, a denied or late approval executes nothing in
  the batch, host tools are dispatched together as one
  `tool_calls_requested` event so the host can run them in parallel,
  and tool result messages append in the original call order
  regardless of completion order. A batch that does not fit the
  remaining tool budget executes nothing. Tool execution failures
  return to the model as structured errors and may retry within the
  per-tool `tool_retries` budget (default 0; enable only for
  idempotent tools); invalid arguments and unavailable tools are never
  retried. The synchronous form executes Lua tools and takes an
  `approval.handler` callback; host tools require the stream form and
  `submit_tool_result`, approvals use `submit_tool_approval`, matching
  chat. An Aitheron run commits its history turn only when it
  completes; a stopped run leaves resident history untouched, records
  context usage, and returns the partial transcript in the result.
  Java (`runAgent`/`agentStream`, Aitheron `run`/`agentStream`) and
  JavaScript (`runAgent`/`agentStream`, Aitheron `run`/`agentStream`)
  expose the same policy, stop reasons, batch ordering, approval, and
  retry semantics; host handlers execute in parallel within a batch and
  approval handlers are bounded by the approval timeout, with
  exceptions and timeouts denying the tool. The bound is a wall-clock
  deadline for the whole approval batch on every surface, including
  the synchronous Lua `approval.handler`: a handler that busy-waits
  past it is interrupted and denied, while a handler blocked inside a
  C call stops at the next Lua instruction, matching Lua tool
  handlers. `step_started` is delivered before the provider call it
  names. The `on_event`/`onEvent` step observer is isolated like an
  observability listener: a throwing observer never fails the run,
  blocks an approval dispatch, or destroys a terminal result. The
  standalone HTTP service exposes a stateless agent run
  (`POST /v1/agent/run`) over the streaming provider transport with the
  same step, tool, token, duration, structured-output, and tool-retry
  budgets (service-capped), executing only operator-allowlisted Lua
  tools the request names under the `tools` token scope; approval,
  host dispatch, `on_event`, Aitheron history, the transcript, tool
  results, and an agent stream are not exposed, and naming approval or
  `on_event` fails explicitly. Scheduled executions do not expose
  agent runs. See the [concurrency guide](concurrency.md) for batch,
  deadline, cancellation, and overhead semantics.
- **Extensions:** manifests declare the extension `version`, the targeted
  `aither_version`, and an integer `compatibility` level. The Runtime can
  load one or more trusted Lua extensions, report declared capabilities, and
  invoke named operations or capability operations. The extension contract
  passes one argument table to each operation.

See the [Java SDK guide](../sdks/aither-java/README.md),
[retrieval guide](retrieval.md), [persistence guide](persistence.md), and
[concurrency guide](concurrency.md) for implementation-specific details.

## Lifecycle, streaming, and concurrency

- The Lua Runtime is created, started, and stopped by its host. Operations
  require a running Runtime. Aitheron management is opt-in; each Aitheron is
  created explicitly, can have its history cleared, and is destroyed
  separately from deleting a persistent session. With a SessionStore, the
  host supplies a stable `session_id`; destroying the resident Aitheron does
  not delete that session, and deleting an active session is rejected.
- A chat stream produces `delta` events (and distinct `reasoning_delta`
  events when the provider streams reasoning) followed by a `completed`
  event with the normalized response. Reasoning deltas are never
  user-visible text. Lua and Java expose pull-based streams; Java's
  `ChatStream` implements the `ChatEventStream` abstraction. Reads can block.
  Closing a stream requests cancellation and discards an incomplete
  Aitheron turn. Prompt cancellation depends on the active provider transport
  honoring cancellation.
- **Cancelling an in-flight provider call:** with the built-in providers on
  the native transport, cancelling closes the provider socket instead of
  waiting for the response, for streaming and non-streaming chat alike. The
  JavaScript SDK accepts an `AbortSignal` for `chat` and `Aitheron.chat` in
  addition to streams and agent runs, including while a stream is still
  opening; an aborted call rejects with an `AbortError`, is never retried,
  and never falls back to another provider. Retry backoff is interrupted as
  well when the call carries a cancellation signal. In Java, cancelling the
  `chatAsync` future cancels the underlying provider call (with or without
  host tools), and closing the Runtime from another thread interrupts a
  synchronous chat that is waiting on the provider. The standalone HTTP
  service cancels the provider call when the client disconnects, for both
  `/v1/chat` and `/v1/chat/stream`; a client half-close counts as a
  disconnect. Embedding, retrieval, indexing, deletion, and embedding
  migration calls carry the same cancellation: JavaScript accepts an
  `AbortSignal` on each of them, closing the Runtime cancels in-flight
  calls in both SDKs, and the service disconnect contract covers the
  retrieval and document routes. Cancellation is checked between
  sequential embedding inputs, batches, scan pages, and VectorStore
  stages, and the cancelled error declares the confirmed partial state
  of an indexing or reindexing call, which is not atomic across
  batches. There is no public cancellation handle for synchronous Java
  calls or for direct Lua/C Shim calls. A custom Lua provider or
  VectorStore that ignores cancellation, a host tool already executing
  outside the Runtime, an approval wait, and DNS resolution cannot be
  interrupted mid-step; those stop at the next attempt or stage
  boundary, where the result is discarded with an explicit `cancelled`
  error (or `timeout` when it only arrives after the total deadline)
  instead of being delivered as a late success. Lua tool handlers run
  under the instruction hook and are interrupted by cancellation like
  by their timeout. Retry backoff inside asynchronous worker-pool
  executions and standalone service calls observes the execution or
  disconnect predicate between sleep slices, so cancellation stops the
  backoff instead of waiting it out.
- `timeout` limits an individual transport operation. `total_timeout` limits
  the whole provider request and defaults to `timeout`; both are expressed in
  seconds in the Lua and Java configurations.
- Calls on one C Shim handle must be serialized by the host. The Java embedded
  Runtime routes Lua operations through an owner executor; `isStarted()` and
  `isClosed()` are read-only lifecycle observations. The service client can
  share an already-started Runtime without taking ownership of its lifecycle.
  Service health and readiness checks require the service transport. The
  client documents its own thread safety; that guarantee does not automatically
  apply to other clients. Thread-safety guarantees are surface-specific.

## C Shim value and ownership rules

The current Shim accepts null, booleans, finite numbers, UTF-8 strings, arrays,
string-keyed objects, and light userdata inputs. Inputs are borrowed; returned
values and errors are owned and must be cleared with their matching functions.
The bootstrap factory receives host configuration and returns a Lua Runtime.
These rules are defined in the public
[Shim header](../native/include/aither/shim.h).

The Shim returns distinct statuses for invalid arguments, Lua errors, invalid
responses, and allocation failures. The error message is owned as well.

The generic value format does not define host-language callback semantics or
make every method reachable through `aither_shim_invoke` a supported SDK API.
The supported host-level contract is the documented and typed surface for each
SDK.

## Error behavior

Lua validation, provider, and adapter failures are raised to the caller.
Asynchronous scheduler submission can additionally return `nil` and a bounded
error code when it cannot accept work. The C Shim maps boundary failures to its
status enum. Java argument validation uses Java exceptions; Runtime failures
propagate as `io.aither.sdk.error.AitherException` with a structured
`AitherErrorCode`, category, and retryable flag, frozen in
[java-api-freeze.md](java-api-freeze.md). The TypeScript SDK carries
the same registry as a closed union on `AitherError`, frozen in
[typescript-api-freeze.md](typescript-api-freeze.md). The HTTP service returns JSON
error codes and HTTP statuses, and intentionally redacts internal provider
details. Wire error codes are shared across surfaces; each language client
preserves failure-vs-success behavior and reports errors using its documented
native error type.

## Compatibility policy

- **Before 1.0:** public APIs may change incompatibly between releases. Each
  breaking change must be called out in release notes with migration guidance.
  Avoid compatibility aliases that are already known to be unused; do not add
  deprecation periods by default.
- **At and after 1.0:** use Semantic Versioning per published SDK package.
  Breaking public API or behavior changes require a major version; compatible
  additions use a minor version; compatible fixes use a patch version.
- **Independent protocols:** version the C ABI, HTTP routes, and extension
  manifest API according to their own compatibility rules. A breaking HTTP
  contract requires a new route major. For extensions, adding API does not
  raise the Runtime compatibility level; altering or removing existing
  extension-facing API does. Extensions below the current level are
  deprecated but still load and remain supported, with an explicit warning
  in their load metadata; extensions above it are rejected until Aither is
  updated. An incompatible C header layout, enum, or function
  contract increments `AITHER_SHIM_ABI_VERSION`. Extend structs only through
  their defined size/version mechanism; otherwise use a new ABI version. Keep
  each rule explicit rather than inferring it from an SDK package version.
- **Public versus internal:** only documented, exported APIs are supported.
  Implementation packages, scheduler plumbing, and undocumented methods
  reachable through the generic Shim may change without being treated as
  supported public APIs.

## Asynchronous host tools and storage

The Runtime supports bounded asynchronous request/result paths for host-owned
tools and storage adapters (`session_store`, `vector_store`). These are
opt-in and require the Runtime to be started with concurrency configured
(`max_in_flight`, `max_queued`, `max_pending_events`).

| Operation | Lua Runtime | Java typed API | JavaScript typed API |
| --- | --- | --- | --- |
| Submit async tool | `runtime:submit_async_tool(request)` | `submitAsyncTool(request)` | `submitAsyncTool(request)` |
| Submit async storage | `runtime:submit_async_storage(request)` | `submitAsyncStorage(request)` | `submitAsyncStorage(request)` |
| Cancel async operation | `runtime:cancel_async_tool(id)` | `cancelAsyncTool(id)` | `cancelAsyncTool(id)` |
| Complete async operation | `runtime:complete_async_tool(id, result, failure)` | `completeAsyncTool(id, result, failure)` | `completeAsyncTool(id, result, failure)` |
| Poll events | `runtime:poll_async_tools()` | `pollAsyncTools()` | `pollAsyncTools()` |

- **Scope:** `submit_async_tool` is a request/result channel for work the host
  executes. It does not consult the tool registry or allowlist, validate an
  `input_schema`, or run tool hooks.
- **Capacity:** async operations share the scheduler's `max_in_flight` with
  other scheduled executions. Use `provider_limits` (`host_tool`,
  `session_store`, `vector_store`, `chat`) to keep one kind from taking every
  slot. Async operations do not use native transport workers.
- **Ownership:** results and cancellations are delivered through local event
  queues drained by `poll_async_tools` / `pollAsyncTools()`, and never appear in
  `poll_executions()`. Native I/O workers
  never call into Lua state; they perform transport work and report results back
  to the owner thread.
- **Deadlines:** each submission carries a `timeout_ms` (default 30s). The
  Runtime enforces the deadline and rejects submissions that would exceed the
  configured `max_pending_events` bound with `EVENT_BUFFER_FULL`.
- **Terminal state:** each accepted operation reaches exactly one terminal
  state: `SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`. Expiry is reported
  by `poll_async_tools` without a completion from the host. A later completion
  or cancellation for the same id is rejected.
- **Queueing:** an operation waiting for a slot cannot be completed yet;
  `complete_async_tool` returns `false` (Lua also returns `not_dispatched`).
- **Lifecycle:** `Runtime:stop(options?)` (Lua), `AitherRuntime.stop(options?)`
  (Java), and `AitherRuntime.stop(options?)` (JavaScript) accept a bounded
  drain/cancel contract:

  - `mode` (`"drain"` default, or `"cancel"`): drain lets in-flight executions
    run to completion, rejects new submissions, cancels queued executions;
    cancel cancels every queued and in-flight execution immediately.
  - `timeout` (number, seconds): deadline for the shutdown; when it expires
    the Runtime stops anyway, cancelling remaining in-flight work.

  Every accepted execution receives exactly one terminal result
  (`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`). In the Lua
  Runtime, terminal stream and completion events produced during
  shutdown are delivered to the host event drain (`poll_events()` /
  `use_event`), and async outcomes stay available through
  `poll_async_tools()`. Cleanup is idempotent: stopping an
  already-stopped Runtime is a no-op.
- **Not HTTP-exposed:** async tool and storage operations are embedded-Runtime
  only; the standalone HTTP service does not expose them.

See the [concurrency guide](concurrency.md) for scheduler limits and
backpressure semantics.
