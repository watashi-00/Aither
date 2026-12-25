# Observability, usage, and cost

The Runtime emits one structured event per completed span: provider calls,
tool calls, retrieval, embeddings, agent steps, agent runs, retries, and
hook failures. Events carry trace correlation, duration, outcome, and
provider-reported token usage. Hosts consume them through a callback or by
polling a bounded buffer, and can read aggregated usage and estimated cost
at any time. Observability never fails a turn: emission is isolated, a
throwing callback is contained, and buffer overflow drops the oldest events
instead of growing memory.

## Event model

Each event is a flat, JSON-compatible table. Fields that do not apply to
the event type are absent.

| Field | Meaning |
| --- | --- |
| `type` | `provider`, `tool`, `retrieval`, `embedding`, `agent_step`, `agent_run`, `retry`, or `hook` |
| `operation` | `chat`, `chat_stream`, `compaction_summary`, `tool_call`, `retrieve`, `index_documents`, `delete_documents`, `embedding_index_status`, `reindex_embeddings`, `prune_tombstones`, `embedding`, `step`, or `run` |
| `sequence` | Monotonic sequence within the Runtime, for ordering |
| `timestamp` | Emission time in epoch seconds |
| `trace_id`, `span_id`, `parent_span_id` | Trace correlation |
| `id` | Event id; the tool call id for tool events |
| `duration_ms` | Span duration in milliseconds |
| `outcome` | `success`, `error`, `timeout`, or `cancelled` |
| `error_code` | Stable error category; error messages are never exported |
| `provider`, `model` | Provider or vector store name and model, when applicable |
| `aitheron_id`, `step`, `tool_name`, `attempt` | Turn context, when applicable |
| `finish_reason`, `stop_reason`, `steps`, `tool_calls` | Provider and agent run detail |
| `result_count`, `document_count`, `input_count`, `dimensions` | Retrieval and embedding detail |
| `usage` | Provider-reported `prompt_tokens`, `completion_tokens`, `total_tokens`; unreported fields stay absent |
| `cost` | `{ amount, currency }` estimate, only when a host price priced the call |
| `payload` | Bounded prompt and tool content, only with host opt-in |

Correlation follows the operation tree. An agent run is the root span, each
step is its child, and the provider and tool spans of a step are children of
the step. A plain chat provider span is a root, and its tool spans are its
children. One Aitheron turn is one trace: memory retrieval, its embedding,
a compaction summary, provider calls, tool calls, steps, and the run share
the `trace_id`. Retrieval embeddings are children of the retrieval span.

The `provider` field is the configured provider identity and `model` comes
from the provider response when it reports one; with resilience fallbacks
the provider name is the primary provider of the configured chain.

Events are emitted when a span completes, so a trace reads in completion
order: children before their parents. A stream emits one provider span per
stream segment, including a `cancelled` span when the host closes it early.

## Configuration

Observability is on by default with payloads redacted. The host configures
it once per Runtime; the same shape works in Lua, JavaScript, and Java
(through `ObservabilityConfig`).

```lua
local runtime = Aither.new({
    chat = { provider = "ollama", model = "llama3.2:latest" },
    observability = {
        enabled = true,           -- default true
        include_payloads = false, -- default false
        max_events = 1024,        -- default 1024, maximum 65536
        prices = {
            currency = "USD",
            models = {
                {
                    provider = "ollama", -- optional; absent matches any
                    model = "llama3.2:latest",
                    prompt_per_million = 0,
                    completion_per_million = 0
                }
            }
        }
    }
})
```

Unknown options, invalid limits, duplicate provider and model prices, and
more than 128 price entries fail Runtime creation. The configuration is
copied at creation; mutating the host table afterwards changes nothing.

## Consuming events

Lua hosts and extensions register a callback before start, or poll:

```lua
runtime:use_event(function(event)
    exporter:send(event)
end)
local events, dropped = runtime:poll_events()
local snapshot = runtime:usage_snapshot()
```

The JavaScript and Java SDKs expose the same contract:
`onEvent(handler)` (also accepted at creation in JavaScript),
`pollObservabilityEvents()`, and `usageSnapshot()`. The SDKs drain the
Runtime buffer after each operation and deliver events in emission order;
a throwing handler never fails the operation, and final events are drained
on stop and close. Registering a handler consumes the buffer, so polling
then only sees events no handler took. Events produced by asynchronous
background work are delivered at the next operation or at stop.

Callbacks run synchronously where they are registered. Keep them bounded
and non-blocking: hand events to a queue or exporter instead of doing
network I/O inline. At most 64 callbacks may be registered.

## Usage aggregation and cost

`usage_snapshot()` returns totals for the Runtime plus bounded breakdowns
by provider and model (at most 128 entries) and by Aitheron (at most 1024
entries); overflow folds into a single marked entry. Totals count provider,
tool, retrieval, and embedding calls, agent runs and steps, retries,
errors, leaf-span duration, and token usage. Token totals come only from
provider-reported usage: `usage_calls` and `unreported_usage_calls` say how
much of the traffic reported usage at all. An Aitheron context snapshot
carries the same totals for that Aitheron under `usage`.

Cost is an estimate computed from the host price table, never from pricing
built into the Runtime. A call is priced when a price entry matches its
provider and model (exact provider first, then model-only) and the provider
reported prompt or completion tokens. Without a table, without a match, or
without reported usage, `cost` is absent, not zero, in events and in the
snapshot; `priced_calls` and `unpriced_calls` keep the coverage visible.
Embedding calls carry no fabricated token usage, so they are not priced
unless a provider reports usage for them.

## Redaction and payloads

By default no prompt, response, tool argument, tool result, document text,
or embedding input is exported, and error messages are reduced to a stable
`error_code`. Setting `include_payloads = true` adds a bounded `payload`
to events: strings truncate at 512 bytes, objects at 32 keys, arrays at 16
items, and nesting at depth 4. Opting in is a host decision with the usual
consequences for exporter retention; the caps bound size, not sensitivity.

## Memory bounds

The event buffer holds at most `max_events` events and drops the oldest on
overflow; drains report how many were dropped, and the snapshot keeps the
cumulative `dropped_events` and `callback_errors` counters. Aggregation
continues even when events drop. Breakdowns, callback registrations, and
callback error records are all capped, so a Runtime that never drains
still has bounded observability memory. Set `enabled = false` to turn
emission off entirely.

## Exporting to OpenTelemetry

Events map directly onto spans in an exporter the host owns; the Runtime
takes no telemetry dependency. This JavaScript sketch uses the OpenTelemetry
API shape and GenAI semantic-convention attribute names:

```js
function toSpan(tracer, event) {
  const span = tracer.startSpan(`${event.type} ${event.operation ?? ""}`, {
    attributes: {
      "gen_ai.provider.name": event.provider,
      "gen_ai.request.model": event.model,
      "gen_ai.usage.input_tokens": event.usage?.prompt_tokens,
      "gen_ai.usage.output_tokens": event.usage?.completion_tokens,
      "aither.trace_id": event.trace_id,
      "aither.span_id": event.span_id,
      "aither.parent_span_id": event.parent_span_id,
      "aither.outcome": event.outcome,
      "aither.error_code": event.error_code,
      "aither.cost.amount": event.cost?.amount,
      "aither.cost.currency": event.cost?.currency
    }
  });
  span.end();
}

const runtime = await createRuntime(configuration, {
  onEvent: (event) => toSpan(tracer, event)
});
```

Events arrive at span completion with `duration_ms`, so an exporter that
needs exact start and end times can derive the start from the delivery
time minus the duration, or record duration as an attribute.

## Metrics exposure

The Runtime core does not serve metrics. The standalone service keeps its
fixed HTTP counters on `/metrics`; token, cost, and trace metrics belong to
the host or to an extension consuming these events. An extension can
aggregate its own counters from the same stream:

```lua
function extension:initialize(runtime)
    self.counters = {}
    runtime:use_event(function(event)
        local key = event.type .. ":" .. (event.outcome or "unknown")
        self.counters[key] = (self.counters[key] or 0) + 1
    end)
end
```

The extension then exposes those counters through its own operation or
transport. Payloads stay redacted for extensions too, unless the host
opted in.
