# Runtime Concurrency and Scale

## Goal

Aither should manage many resident Aitherons in one Runtime and allow independent
Aitheron executions to make progress concurrently without creating one operating
system thread, Lua state, model instance, or idle socket per Aitheron.

The scale target is **10,000-20,000 resident logical Aitherons**. The number of
simultaneous provider requests is a separate capacity, measured and controlled
at runtime. Aither must not claim that a provider can generate responses for
20,000 requests at once: model throughput, connection limits, quotas, and
provider rate limits determine that ceiling.

## Terms

- **Chat**: stateless text generation; the host supplies conversation history
  for each request.
- **Embedding**: a separate provider operation that converts input text to a
  vector.
- **Aitheron**: opt-in, long-lived logical configuration and optional conversation
  state; it is not a loaded model instance.
- **Provider model**: an external resource whose loading and residency are
  controlled by the provider, not by Aither's Aitheron limit.
- **Execution**: one unit of work performed for an Aitheron. An Aitheron may have at
  most one active chat turn initially, preserving turn ordering.
- **In-flight execution**: an execution waiting on provider or host I/O.
- **Runnable execution**: an execution that can make progress without waiting
  for external I/O.
- **Queued execution**: accepted work waiting for an active-execution slot.
- **Resident Aitheron capacity** and **in-flight execution capacity** are separate
  limits and must have separate configuration and metrics.

The Lua option `aitherons_enabled = true` enables Aitheron management;
`max_resident_aitherons` limits the number of logical Aitherons held by Aither.
`concurrency.max_in_flight` limits concurrent executions. Neither setting
reports how many model weights a provider currently has loaded. Runtime
configuration, host configuration, `concurrency`, `tools`, and Aitheron
configuration are closed sets: an unknown key fails at construction or
creation instead of being silently dropped, so a typo cannot discard a
declared limit or policy. Batch Aitheron creation counts only entries that
were actually created against `max_resident_aitherons`; a batch that exactly
fits the remaining capacity succeeds, failed entries consume no capacity,
and no entry is admitted past the cap.

## Current implementation

The synchronous APIs remain available:

- Java routes native calls through one owner executor per `AitherRuntime`;
  synchronous entry points wait for their operation to complete.
- Opening an HTTP stream connects and reads response headers before returning.
- Reading a stream blocks in the native socket transport.
- Lua Aitheron chat calls the provider synchronously and stores conversation
  history in memory.
- Each Aitheron can have one active chat stream, but this does not provide
  concurrent provider I/O within one Runtime.

The Lua Runtime also has an active worker-pool path for chat streams from
Ollama, OpenAI, and Anthropic. It uses a fixed native worker pool and resumes
Lua coroutines only when the owner thread calls `poll_executions()`. Workers
perform network I/O only; they never access Lua state or Aitheron history.
Synchronous Java APIs and pull-based streams remain blocking. The Java SDK
exposes this worker path only through `Aitheron.chatAsync(...)`, which returns
a `CompletableFuture`.

The standalone service also uses its bounded native worker pool for stateless
chat requests. It advances the Runtime's pull-based chat stream on the Lua
owner thread, uses the worker transport for provider I/O, and closes the stream
when the HTTP response is cancelled or the client disconnects. The worker pool
supports both TCP and TLS requests; HTTPS use depends on the native TLS backend
being available.

## Recommended execution model

Use one owner thread per Lua state and cooperative scheduling for many
independent executions:

1. The host submits work to a Runtime.
2. The Runtime validates it, creates an execution record, and queues it if no
   active-execution slot is available.
3. Lua runs the execution until it needs provider or host I/O.
4. The transport reports readiness or completion without blocking the Lua
   owner thread.
5. The scheduler resumes the execution on the Lua owner thread.
6. Completion, failure, cancellation, or deadline expiry releases its
   execution slot and advances queued work.

Only the owner thread may access a Lua state. Native I/O workers, if needed by
a selected transport backend, must report completions to the owner thread and
must never call Lua directly. Aitheron state, history, and extension callbacks
remain serialized on that owner thread.

Do not create a thread per Aitheron. Coroutines represent suspended logical work;
they are not operating system threads. The number of active network operations
is bounded independently of the number of coroutines and Aitherons.

### Transport modes

Both transport modes should drive the same execution state machine:

- **Active mode**: Aither owns a non-blocking transport driver and advances it
  through Runtime polling.
- **Passive mode**: Aither exposes transport requests to the host and accepts
  their completion events back into the Runtime.

The provider adapter and HTTP protocol should not need separate concurrency
semantics for these modes. A blocking transport may remain as a compatibility
adapter, but it must not be used by the high-concurrency path because it stalls
the owner thread.

The first active backend is a portable fixed-size native worker pool. It is
bounded by `worker_count` and `max_in_flight`; each worker handles one complete
provider stream at a time, so `worker_count` is the maximum number of concurrent
provider streams. A larger `max_in_flight` is accepted and allows requests to
wait in the native pool; it does not multiplex I/O or increase worker
parallelism. The pool does not create one thread per Aitheron. Its event ring is
bounded by `max_pending_events`. When the ring is full, a worker stops reading
its socket and waits until the Runtime drains events.
This worker-pool path supports TCP and TLS provider requests when the native
TLS backend is available. It does not allow workers to access Lua state
directly; Java async submissions still enter through the Runtime owner-thread
boundary.

### Execution lifecycle and overload

The scheduler prototype should use explicit states:

```text
QUEUED -> RUNNABLE -> WAITING_IO -> RUNNABLE -> SUCCEEDED
                                  \-> FAILED
       \-> CANCELLED
       \-> TIMED_OUT
```

An accepted execution receives an opaque identifier and an end-to-end
monotonic deadline. The deadline includes time spent waiting in the Runtime
queue; work whose deadline expires before admission must not start a provider
request. Provider operations retain their individual operation timeout.

Initial scheduling rules:

- Permit at most one accepted or running chat execution per Aitheron so turns do
  not race or reorder. A second submission for that Aitheron returns an explicit
  `AGENT_BUSY` result.
- Enforce independent in-flight and queued limits per Runtime and per
  provider/model.
- Reject submissions explicitly when the queue is full; do not silently drop
  or hold unbounded work.
- Use fair scheduling across provider/model queues so one saturated provider
  does not indefinitely block other providers.
- Cancellation, failure, and timeout are terminal outcomes. Aitheron history is
  committed only after successful completion, matching current stream
  behavior.
- Bound pending stream events per execution. If a consumer is not reading,
  pause transport reads or fail explicitly when the buffer limit is reached;
  never silently discard response deltas.
- Runtime shutdown cancels queued and in-flight work, closes transport
  resources, and delivers a terminal result for each accepted execution.

These are prototype semantics and should be covered by deterministic scheduler
tests before they become public API guarantees.

### API compatibility

Keep the existing pull-based blocking Java and Lua APIs as convenience
facades. They may wait for an execution event on the caller's thread, but must
not hold a Runtime-wide monitor while waiting for provider I/O.

Add a non-blocking submission/poll or completion-based API for hosts that need
to drive many executions concurrently. Define thread-safety explicitly:

The Java SDK currently exposes completion-based Aitheron chat through
`chatAsync(...)`; synchronous chat and
pull-based `ChatStream` reads remain blocking.

- A Runtime has one Lua owner thread.
- Host threads may submit or cancel work through a thread-safe boundary.
- Lua callbacks and state changes run only on the owner thread.
- No callback executes while holding a global lock across network I/O.

The first passive control-plane API is implemented experimentally in the Lua
Runtime. It is owner-thread-only and is not yet a stable Java SDK API:

```lua
local execution_id, error_code = runtime:submit_execution(
    request,
    provider_key,
    deadline_ms,
    aitheron_id
)
local events = runtime:poll_executions()
runtime:complete_execution(execution_id, response, error)
runtime:cancel_execution(execution_id)
runtime:acknowledge_execution_cancel(execution_id)
```

Enable it with a `concurrency` Runtime option containing `max_in_flight` and
`max_queued`, plus optional `max_pending_events` and `provider_limits`.
Deadlines are absolute values from the native monotonic clock, in milliseconds.
This API only owns scheduling; it does not yet turn the existing synchronous
HTTP provider into concurrent I/O. `Runtime:stop()` supports a bounded
drain/cancel contract:

- **drain** (default): stops accepting new submissions, lets in-flight
  executions run to completion, cancels queued executions, and stops once the
  scheduler is idle or the timeout expires.
- **cancel**: cancels every queued and in-flight execution immediately, then
  stops.

In both modes every accepted execution receives exactly one terminal result
(`SUCCEEDED`, `FAILED`, `TIMED_OUT`, or `CANCELLED`). Terminal stream and
completion events produced during shutdown are delivered to the host event
drain, so they stay observable through `runtime:poll_events()` or
`use_event` callbacks after `stop()` returns; async tool and storage
outcomes stay available through `runtime:poll_async_tools()`. Cleanup is
idempotent: stopping an already-stopped Runtime is a no-op. If a cleanup step fails, the
remaining steps still run, the Runtime becomes `STOPPED`, and `stop()` then
raises the collected errors. Options: `mode`
(`"drain"` or `"cancel"`, default `"drain"`) and `timeout` in seconds; when the
deadline expires the Runtime stops anyway, cancelling any remaining in-flight
work.

The Runtime also exposes an active stream API for providers that explicitly
support the worker transport. The built-in Ollama, OpenAI, and Anthropic chat
adapters enable it over HTTP or HTTPS:

```lua
local execution_id, error_code = runtime:submit_aitheron_chat_stream(
    aitheron_id,
    { role = "user", content = "hello" }
)
local events = runtime:poll_executions()
-- events.stream_events contains { id, aitheron_id, event } deltas/completions
runtime:cancel_execution(execution_id)
```

Every accepted stream emits exactly one terminal stream event: the
`completed` event on success, or a `{ type = "cancelled" | "timed_out" |
"failed" }` event otherwise, including streams cancelled or expired while
still queued. When the model calls a host-owned tool, the stream emits a
`tool_call_requested` event and parks without consuming a worker; deliver
the result with
`runtime:submit_execution_tool_result(execution_id, call_id, envelope)`,
where the envelope is `{ ok = true, result = ... }` or
`{ ok = false, error = { code = ..., message = ... } }`. The stream resumes
on the next `poll_executions()` call. Cancellation and the total deadline
still apply while parked.

Driving executions does not require busy-polling. `poll_executions()` is
non-blocking; `wait_executions(timeout_ms)` parks the owner thread until
execution events are available, the nearest execution deadline approaches,
or the timeout expires, and returns the same event table as
`poll_executions()` (possibly empty on timeout):

```lua
local events = runtime:wait_executions(1000)
```

The native worker pool signals the wait when a worker enqueues a data or
terminal event, so wakeup latency does not depend on a poll interval and an
idle wait burns no owner-thread CPU. The wait never parks past the nearest
execution deadline, so total deadlines are enforced while parked, including
for executions still queued in the scheduler or the native pool. A nil
`timeout_ms` waits until the next event or deadline and returns immediately
when no execution is in flight. Cancellation and host tool results are
owner-thread calls, so a host that must issue them while executions run
should pass a bounded `timeout_ms`; those calls are delayed by at most that
bound. The Java SDK async chat coordinator drives executions with the
host-projected form, `wait_executions_for_host(timeout_ms)`, instead of a
fixed polling interval. That wait parks the same way, consumes stream
delta and terminal batches inside the wait, and returns only projected
completions (`id`, `state`, `result`, `error`, with chat responses
projected to the fields the SDK reads) plus generic requests,
cancellations and `tool_call_requested` events when present; empty
arrays are omitted. A slice never parks on the worker pool while a task is
ready or a consumed batch carried stream events; it drains that ready work
first, still bounded by the slice timeout. Direct Lua consumers keep
`wait_executions` and its full event shape. The coordinator runs bounded
10 ms slices back to back
inside one owner-thread task while no other owner work is queued, and
requeues behind queued owner work between slices, so queued submissions,
cancellations, and shutdown are not delayed further than one slice. The
JavaScript SDK has no `poll_executions` loop to convert.

For active worker-pool streams, the total deadline starts when the Runtime
accepts the submission. Time spent in the scheduler queue, setting up the
provider request, and waiting in the native worker-pool queue all consume that
same deadline. An expired or cancelled request still waiting in the native
queue is removed without opening a provider connection.

Call `runtime:concurrency_diagnostics()` on the Runtime owner thread to inspect
a snapshot of the native pool:

```lua
local stats = runtime:concurrency_diagnostics()
print(stats.workers_busy, stats.pool_queued)
print(stats.queue_wait_ms.average, stats.queue_wait_ms.maximum)
```

`workers_busy` is the number of workers currently handling requests;
`pool_queued` is the number of accepted requests waiting for a worker.
`queue_wait_ms.average` and `queue_wait_ms.maximum` summarize elapsed queue
time for requests that have started, in milliseconds. `queue_wait_ms.samples`
is the number of requests included in those cumulative pool-lifetime metrics.
Queued requests that expire or are cancelled before starting are not included
in the queue-wait samples. Before the first active stream, the diagnostics
report zero values.

Configure `concurrency.worker_count` to choose the number of native workers; it
defaults to `min(16, max_in_flight)` and must not exceed 256 or
`max_in_flight`. `worker_count` is the I/O concurrency knob: it is the maximum
number of provider streams in progress at once, and a long stream holds its
worker for the whole response, so size it for the number of simultaneous
streams the host expects, not for resident Aitherons. Raising `max_in_flight`
alone only deepens the queue in front of the same workers. The 256 cap is a
sanity bound on thread creation; provider quotas, rate limits, and file
descriptors bound real deployments earlier, and `provider_limits` can cap a
single provider below the pool size. The measurements behind these defaults,
including why multiplexed provider I/O was not adopted, are in
[performance](performance.md). `max_in_flight` is also the maximum number of
tasks submitted to the native pool; `max_queued` remains the scheduler's additional waiting
capacity. The sum of those two limits and `max_pending_events` are each capped
at 65,536. The pool is created on the first active stream and released by
`Runtime:stop()`. Active Aitheron chat streams use the scheduler provider key
`"chat"` for `provider_limits`. The active transport enforces a 16 MiB maximum
request size and the provider's `max_response_bytes` limit (16 MiB by default).

The Lua API must only be called on the Runtime's owner thread. The Java SDK
provides a completion-based wrapper for Aitheron chat; it submits and polls
work through the owner-thread boundary rather than exposing Lua state to
arbitrary threads.

The first prototype should exercise a single owner thread and an asynchronous
command/completion queue. Calls from other host threads may enqueue commands
and signal cancellation, but all Lua state transitions remain on the owner
thread. Do not hold a Runtime-wide lock while waiting for I/O or for a
completion.

The Lua scheduler prototype uses this shape:

```lua
local execution_id, error_code = scheduler:submit(
    request,
    provider_key,
    deadline_ms,
    aitheron_id
)
local events = scheduler:poll()
-- events.requests are ready for an active driver or passive host
-- events.cancellations must be acknowledged after transport interruption
scheduler:complete(execution_id, response, error)
```

`submit` rejects work with `AGENT_BUSY`, `QUEUE_FULL`, `EVENT_BUFFER_FULL`, or
`TIMED_OUT`; successful submissions return an execution identifier.
`poll()` returns ready requests, cancellation requests, and terminal completion
events. This is an internal prototype, not yet a stable Runtime or SDK API.

## Agent loop execution

An agent run executes on the Runtime owner thread like chat. Each step is
one provider call; the tool calls in one assistant message form one batch.
Within a batch, approval decisions are collected first and a denied or
late approval executes nothing in the batch. Host tools are then
dispatched together in one `tool_calls_requested` event, so the host SDK
can execute them in parallel on its own threads or event loop while the
Runtime parks the stream; Lua tools execute sequentially on the owner
thread after the host batch completes. Tool result messages and
`tool_call_finished` events are emitted in the original call order
regardless of host completion order, so the transcript the model sees is
deterministic. Retried tools form a new round of the same batch and count
against the same tool budget.

Bounds are explicit and checked before side effects where the batch
shape allows it: `max_steps` provider calls, `max_tool_calls` tool
executions including retries (a batch or retry round that does not fit
executes nothing), `max_total_tokens` summed provider-reported tokens
(checked after the provider response, before its tools run), and a run
deadline from `total_timeout` capped by `max_duration_ms`. Per-tool
timeouts and the approval timeout are also capped by the remaining run
deadline; a host result or approval decision that arrives after its
deadline becomes a structured `tool_timeout` failure or an approval
denial instead of executing late. The approval timeout is a wall-clock
deadline for the whole batch, including the synchronous Lua approval
handler, which runs under an instruction hook so a busy-waiting handler
is interrupted and denied at the deadline. `step_started` is delivered
to the stream consumer, and to the `on_event`/`onEvent` observer,
before the provider call it names; a throwing observer is isolated and
never fails the run or destroys its terminal result. Cancellation closes the stream and
takes effect between steps and while parked on host dispatch; an
in-flight provider call is bounded by its transport timeout rather than
interrupted mid-call, because agent steps use the non-streaming provider
call so providers without streaming support can run agents.

Per-step allocation is bounded by the run policy: one step event pair,
one started and finished event per tool attempt, one entry per call in
the current batch, and the working transcript, whose tool results are
truncated to `max_tool_result_bytes` each. The transcript grows with
steps and tool calls, and each provider call copies it for hooks exactly
like chat; the terminal result copies the transcript and tool messages
once. There is no per-step allocation that scales with anything other
than the current transcript and batch.

Measured with `benchmarks/aither/agent_loop_overhead.lua` (synthetic
provider answering immediately, Lua 5.5.1, Linux x86_64, AMD EPYC 9D25,
median of five rounds of 3,000 operations), orchestration only:

| Workload | Direct chat | Agent loop | Overhead |
| --- | ---: | ---: | ---: |
| One step, no tools | 36 us/op | 46 us/op | about 10 us |
| Three Lua tool steps plus final answer | 269 us/op | 356 us/op | about 87 us, roughly 22 us per step |

The percentages against an immediate synthetic provider (about 26% and
32%) overstate the cost next to any real provider call, which is
milliseconds at best; the absolute per-step overhead is the number to
budget with. Re-run the benchmark on the target machine before quoting
it for capacity planning.

## Capacity controls

Use explicit, independently enforced limits:

- Maximum resident Aitherons per Runtime.
- Maximum in-flight executions per Runtime.
- Maximum in-flight requests per provider/model.
- Maximum queued executions and a documented overload policy.
- Maximum active streams and response bytes per stream.
- Maximum history messages or bytes per Aitheron, with an explicit truncation or
  rejection policy.
- Total Runtime memory budget where the host allocator can enforce it.
- Per-execution deadlines and cancellation.

When capacity is exhausted, reject or queue work according to the configured
policy; never create unbounded threads, sockets, queues, histories, or response
buffers. Provider-specific concurrency and rate limits must be honored.

## Measurement plan

Resident state is measured with the current resident-capacity runner. Repeat
the resident-Aitheron matrix with:

```powershell
python .\benchmarks\aither\resident_capacity_orchestrator.py `
  --scales 1000 10000 20000 `
  --profiles empty instructions history_one_turn --paths lua
```

Each scale runs in its own process. Output is written to
`benchmarks/results/resident/<run-id>/` (`results.json`, `results.csv`,
`report.md`, `environment.json`). Record:

- Resident memory and Lua heap after creating 1,000, 10,000, and 20,000 idle
  Aitherons.
- Memory per Aitheron with empty history and with representative instructions and
  history.
- Maximum sustainable in-flight executions at increasing concurrency levels.
- Throughput, queue wait, p50/p95/p99 latency, CPU, open sockets, and event-loop
  lag.
- Cancellation and deadline latency under load.
- Memory and latency after repeated create/destroy and completion cycles.

The scheduler prototype's burst-and-queue benchmark (`scheduler_scale.lua`,
active limits of 1 to 20,000 with twice as many queued requests and a
deterministic 8-18 ms virtual service delay) was removed with the old
unified runner; the scheduler figures below are historical. They measured
scheduler bookkeeping and the fake driver's state, not real socket, TLS,
kernel, provider, or process-RSS costs, and must not be described as
20,000 concurrent provider calls. The current replacement for operational
measurement is the capacity characterization harness in
`benchmarks/aither/capacity/`, which drives the real worker pool against
a controlled loopback provider and records RSS, latency percentiles,
throughput, saturation, overload backpressure, recovery, and
cancellation cost; results and limits are in
[performance.md](performance.md).

The largest successful scales in a report are a machine-specific measurement,
not portable defaults or a universal support guarantee. No CI timing
threshold is set until a stable cross-run baseline exists.

### Initial resident-Aitheron baseline

The latest local Windows run with Lua 5.5.1 produced the following Lua-heap
measurements. The reproducible matrix and full scenario values are in
[performance.md](performance.md):

| Scenario | Aitherons | Retained Lua heap | Approx. bytes per Aitheron |
|---|---:|---:|---:|
| Empty history and no instructions | 1,000 | 254.5 KiB | 261 B |
| Empty history and no instructions | 10,000 | 2,599.6 KiB | 266 B |
| Empty history and no instructions | 20,000 | 5,242.2 KiB | 268 B |
| Unique instructions with 256 repeated characters | 20,000 | 11,247.0 KiB | 576 B |
| One short chat turn per Aitheron | 20,000 | 10,429.0 KiB | 534 B |

This is a baseline for Lua-managed state only, not a Runtime capacity guarantee:
it excludes native allocations and process RSS, and does not include active
network requests. The instruction scenario includes a unique Aitheron identifier
in addition to the repeated characters. The history scenario is one short turn,
not a representative long conversation. The current runner records process
memory by benchmark phase, but does not attribute native memory per
Aitheron. Re-run on both CI platforms and include representative long histories
and end-to-end provider load before setting capacity defaults.

### Initial in-flight-only scheduler baseline

The scheduler prototype was previously measured on Windows with Lua 5.5.1 and a
deterministic fake transport without a queued burst. At 20,000 in-flight
executions it retained 5,708 KiB of Lua heap, approximately 292 bytes per
execution, and completed the submit and completion loops in 0.039 and 0.020 CPU
seconds respectively. After completions were polled and references collected,
the measured heap delta was 0.06 KiB. That historical profile is not directly
comparable to the current burst-and-queue profile.

That historical benchmark shared one small request table. The current fake
profile creates a small unique request body per accepted execution, but models
no socket buffers, TLS state, kernel resources, provider behavior, or per-row
process RSS. Both profiles validate scheduler bookkeeping only; neither is
evidence that a provider or native transport can sustain 20,000 concurrent
requests.

Use a fake provider to isolate Aither's scheduling overhead from model
throughput. Use a real local model/provider to establish the actual end-to-end
limit; do not use that result as a universal Runtime concurrency guarantee.

Initial benchmark loads should step through 1, 16, 64, 256, and 1,024
in-flight executions, then increase toward 10,000-20,000 only if memory,
latency, file descriptors, and provider limits remain within the chosen
budgets. Establish numeric pass/fail thresholds from measured baselines rather
than guessing them.

## Implementation sequence

1. Measure current Aitheron and history costs at 1,000, 10,000, and 20,000
   resident Aitherons.
2. Define execution lifecycle, queueing, overload, cancellation, and fairness
   semantics.
3. Prototype the scheduler with a deterministic asynchronous fake transport.
4. Integrate the passive scheduler control plane with the Lua Runtime and
   explicit runtime/provider/queue limits.
5. Validate the active fixed worker-pool backend, including backpressure,
   cancellation, deadlines, TLS, and Windows/Linux socket behavior.
6. Add Java wrappers and cross-thread command/completion queues while retaining
   blocking facades.
7. Add resource limits and validate them under load before raising defaults.

## Acceptance criteria

- 10,000-20,000 resident Aitherons do not require a proportional number of OS
  threads, Lua states, model instances, or idle sockets.
- Independent executions can make progress concurrently up to explicit
  runtime and provider limits.
- No Lua state is accessed concurrently from multiple threads.
- Slow provider I/O does not hold a Runtime-wide lock or block unrelated
  executions.
- Queues, histories, response buffers, and in-flight work have explicit,
  testable bounds.
- Active and passive transports produce the same execution, cancellation, and
  completion semantics.
- Performance claims are backed by reproducible benchmarks on both supported
  native platforms.
