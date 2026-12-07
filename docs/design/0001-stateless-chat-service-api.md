# ADR 0001: Stateless chat over the HTTP service

- Status: Proposed
- Date: 2026-12-07
- Scope: Service API and Runtime execution model

## Context

The service exposes health, metrics, persistence, embeddings, document
indexing, and retrieval under `/v1`. It does not expose chat. The Runtime
already supports normalized stateless chat and text streaming, but the
service's Lua owner loop must remain responsive while providers wait on
network I/O. Calling a synchronous chat provider directly from a request
handler would serialize unrelated service work on that owner loop.

The existing active native worker path supports a bounded set of Ollama
Aitheron chat streams over plain HTTP; it is not yet a general stateless chat
API. The passive execution scheduler is an experimental control plane and
does not itself perform provider I/O.

## Decision

Recommend adding two additive, stateless routes:

- `POST /v1/chat` returns one normalized response.
- `POST /v1/chat/stream` streams normalized Server-Sent Events (SSE).

Both routes use a configured chat provider and model selected by the trusted
service operator. The request supplies messages and only explicitly allowlisted
generation options. It must not choose a provider, model, base URL, credential,
or internal `_aither_*` option. Provider-specific options are accepted only
when the configured provider declares them as allowed. Tool calls, reasoning
payloads, and multimodal content are not part of the initial service contract;
unsupported content fails explicitly.

The request shape is:

```json
{
  "messages": [
    {"role": "user", "content": "Explain embeddings in one sentence."}
  ],
  "options": {"temperature": 0.2}
}
```

The non-streaming response contains the normalized assistant `message`, the
selected `model`, `finish_reason`, and `usage` when supplied by the provider.
The stream emits `delta` events followed by one `completed` event containing
the normalized final response:

```text
event: delta
data: {"content":"An embedding "}

event: completed
data: {"message":{"role":"assistant","content":"An embedding is a vector."},"model":"...","finish_reason":"stop","usage":{}}
```

Once an SSE response has started, a provider failure is emitted as a terminal
`error` event; before the stream starts, normal HTTP error responses are used.
The client disconnect requests cancellation, and the handler closes the
underlying stream and transport. Providers that cannot honor cancellation are
documented as best-effort only; the server still releases its own bounded
resources.

Extend the active worker path so stateless chat uses the existing bounded
worker pool, owner-thread completion delivery, and Runtime cancellation
boundary. Do not call a blocking provider on the HTTP owner loop or expose Lua
state to native workers. Reuse existing request admission, body-size, and
overload controls. Bound message count and aggregate message bytes; use the
configured operation deadline (30 seconds by default) for the complete
provider operation. A full worker queue returns `503 service_busy`; deadline
expiry returns `408`; provider failures return `502`.

Chat provider readiness is included in `/readyz` only when chat is configured.
Add fixed route labels for both endpoints and operation counters; metric labels
must never include message content, request IDs, model-provided values, or
other unbounded input. Logs contain only the existing bounded route, status,
request ID, and duration fields.

## Alternatives considered

1. **Call synchronous chat from the handler.** Simple, but a slow provider
   blocks the Runtime owner loop and delays unrelated requests and health
   checks.
2. **Use only the passive scheduler.** Keeps Lua ownership correct, but leaves
   provider transport and completion handling to the host and does not provide
   a complete service-side execution path.
3. **Extend the active worker path for stateless chat (recommended).** Reuses
   the bounded I/O and owner-thread completion model while adding the missing
   stateless operation. It requires explicit request limits, cancellation, and
   worker tests.

## Consequences and contract impact

- This adds `/v1/chat` and `/v1/chat/stream`; it does not change existing route
  semantics or make the service stateful.
- Update `docs/service.md`, `docs/sdk-contract.md`, and SDK capability tables
  when implementation lands. Mark HTTP chat supported only after the route and
  its tested provider path are available.
- The Java HTTP client and Spring integration must preserve the same
  allowlist, response, error, deadline, and cancellation semantics.
- Tool calling and multimodal support remain explicitly out of scope.

## Test plan

- Lua handler tests with deterministic fake providers for success, validation,
  readiness, provider failure, deadline, queue saturation, and unsupported
  content.
- Scheduler/worker tests for stateless request completion, bounded event
  delivery, ordering, cancellation, shutdown, and owner-thread-only Lua
  access.
- HTTP integration tests for JSON and SSE framing, disconnect cancellation,
  request limits, authentication, fixed metrics labels, and absence of prompt
  or response text in logs.
- Run the existing Lua runtime and service integration suites on Linux and
  Windows; retain a health/readiness-under-load regression test.

## References

- [Service contract](../service.md)
- [SDK contract](../sdk-contract.md)
- [Runtime concurrency](../concurrency.md)
- [Issue #24](https://github.com/watashi-00/Aither/issues/24)
