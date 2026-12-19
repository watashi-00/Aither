# Capacity characterization benchmark

Operational characterization of the Runtime under load (issues #186
and #105): process RSS, latency percentiles, throughput, native
worker-pool saturation and scale, long slow streams, owner-thread
polling CPU, idle/busy worker-pool RSS, overload backpressure,
recovery, and cancellation cost. This complements the
resident-capacity benchmark in the parent directory, which
measures retained Lua heap per resident Aitheron and the resident ceiling.
Nothing here replaces those numbers, and no number here is a supported
capacity guarantee.

## Run it

Build the native runtime and Lua 5.5 first (see
[docs/BUILDING.md](../../../docs/BUILDING.md)), then one command from the
repository root:

```bash
python3 benchmarks/aither/capacity/capacity_benchmark.py
```

That runs the full matrix: short load scenarios repeat three times and
the report uses the median run; resident RSS, long-stream, and
worker-pool RSS scenarios run once (long streams take 10 to 40 s each
by construction and the provider delay is deterministic, so the
concurrency is the percentile sample count). A shorter smoke
matrix:

```bash
python3 benchmarks/aither/capacity/capacity_benchmark.py --profile quick --repeat 1
```

Options: `--lua` (Lua 5.5 binary, default `native/.deps/lua-5.5.1/lua`
then `lua` on PATH), `--native-dir` (default `build/native`),
`--output-dir`, `--repeat`. Results are written to
`benchmarks/results/capacity/<run-id>/` as `results.json`,
`environment.json`, and `report.md`. Results are not committed.

On Windows, run the same script with the Windows native build in
`build/native`; RSS is read through `GetProcessMemoryInfo` instead of
`/proc`. The published baseline in
[docs/performance.md](../../../docs/performance.md) was measured on Linux;
re-measure before comparing platforms.

There are no pass/fail thresholds. The manual
`capacity-benchmark` GitHub Actions workflow runs the quick profile and
uploads the report as an artifact; it is informational and never gates a
pull request on shared-runner timing.

## What is measured

Each scenario runs in its own Lua child process
(`capacity_workload.lua`), driven by `capacity_benchmark.py`. The child
emits JSON lines; phase lines are barriers where the orchestrator samples
steady-state process RSS before releasing the child. Peak RSS is sampled
every 5 ms for the whole scenario. Lua heap is `collectgarbage("count")`
after a full collection.

| Scenario | Load | Provider path |
| --- | --- | --- |
| `resident` | 0 / 1,000 / 10,000 / 20,000 residents with unique instructions, plus 10,000 with one history turn | Fake chat provider, in process |
| `sync_mixed` | Cycles of 4 chat, 2 streaming, 1 host-tool loop, 1 retrieval against a 1,000-document corpus (64 dimensions) | Fake chat and embedding providers, in-memory vector store, no network |
| `worker_sweep` | 1 to 64 concurrent Aitheron chat streams at 4 workers; 32 concurrent at 1 / 2 / 8 workers; a 10-chunk streaming shape; 32 concurrent with 10,000 idle residents; worker scale at 16 / 32 / 64 / 128 / 256 workers against 64 to 256 concurrent | Ollama adapter against the controlled loopback server, 50 ms provider delay unless stated |
| `long_stream` | First chunk at 100 ms, then one chunk every 500 ms for 10 s (21 chunks); concurrency 8 to 64 against 4 to 64 workers; one shape repeated with 1 ms and 5 ms poll intervals instead of busy-polling | Controlled loopback server; aggregate delivered chunks/s, first-delta percentiles, process CPU in cores |
| `worker_pool_rss` | Pool created and idle after one short stream per worker, at 4 / 16 / 64 / 128 / 256 workers | Controlled loopback server; RSS barriers before the pool exists and with it idle, thread count, VmSize |
| `overload` | 32 submissions against workers 4, `max_in_flight` 8, `max_queued` 8, 200 ms provider delay, with a latency probe before and after | Controlled loopback server |
| `cancel` | Cancel queued and in-flight executions (5 rounds), then a normal probe | Controlled loopback server, 5 s provider delay for cancelled work |

## Why two provider paths

The deterministic fake chat provider declares
`supports_worker_transport = false`, so it cannot exercise the native
worker pool at all; synchronous scenarios use it to isolate Runtime cost
from network and model latency. Worker-pool scenarios therefore use a
controlled transport: a loopback HTTP server in the orchestrator process
speaking the Ollama streaming protocol, with delay, chunk count, and
chunk interval taken from a directive in the benchmark message. Provider
latency is constant by construction, while the scheduler, native pool,
sockets, HTTP parsing, queueing, backpressure, and cancellation are the
real code paths. This measures the Runtime operating envelope, not model
inference, provider quotas, TLS, or wide-area network behavior.

## Methodology notes

- Synchronous per-operation latency is reported as batch means with
  percentiles over batches, using CPU time (`os.clock`). Single-operation
  timing would mostly measure clock call overhead and granularity, which
  are the same order as one fake-provider operation. The synchronous API
  runs on one owner thread, so this is a per-operation cost, not a
  concurrency result.
- Worker-pool latency is wall time from submit to first delta and to the
  terminal completion, on the native monotonic clock with 1 ms
  resolution. Values at or below 1 ms are resolution-bound, not exact.
- The owner thread busy-polls `poll_executions()`, which is how the
  pull-based API is driven. That CPU cost is part of the measured system.
  A host that polls on a timer trades latency for CPU differently. The
  long-stream rows with a poll interval sleep between polls instead;
  process CPU is child-process CPU time (`os.clock`) over the collect
  loop divided by wall time, in cores. During a long stream the workers
  are blocked on the socket, so the busy-poll rows measure the owner
  thread's polling loop (poll plus a diagnostics snapshot per
  iteration, as in the original harness).
- The loopback server's listen backlog is 1024. With the socketserver
  default of 5, simultaneous connects past a handful drop SYNs and
  clients wait out TCP retransmission backoff, which measures the
  harness instead of the pool; that artifact produced second-scale
  first-delta latencies at 16+ workers before it was fixed.
- Idle worker-pool RSS is sampled after one short stream per worker,
  so every worker's stack and socket buffers have been touched; it is
  the idle cost a host retains after use, not the untouched-thread
  floor. Busy-pool RSS is the peak RSS of the long-stream runs. VmSize
  includes reserved thread stacks and per-thread allocator arenas; it
  is virtual size, not resident memory.
- Throughput is submitted concurrency divided by batch makespan. With a
  fixed provider delay, the ceiling is workers divided by delay; the
  sweep shows where queueing, not throughput, absorbs extra concurrency.
- Queue depth is the peak `pool_queued` observed while polling;
  queue wait is the pool's own cumulative `queue_wait_ms` diagnostic for
  that Runtime (each sweep level uses a fresh Runtime).
- The fake provider records every call; the synchronous scenario resets
  it at each batch boundary so that bookkeeping does not grow into the
  measurement. Aitheron history is committed only on success, so
  cancelled turns do not accumulate.
- Cancelled provider requests leave the loopback server's handler
  thread sleeping until its deterministic delay expires; the client
  socket is closed, but server-side thread counts after cancellation do
  not reflect client concurrency.
- RSS is the Lua child process only. It includes the interpreter, native
  transport, OpenSSL, and allocator retention; it excludes the
  orchestrator and its loopback server, any SDK host process (JVM, Node),
  and provider/model memory. RSS after a burst does not necessarily
  return to baseline because allocators retain arenas; retained Lua heap
  after garbage collection is reported separately for that reason.

## What is not measured

- Real model or hosted-provider latency, token throughput, rate limits,
  or quota behavior.
- TLS, non-loopback networking, or the standalone HTTP service surface.
- Java/JNI or JavaScript SDK host overhead.
- Long histories, large payloads, extension loading, persistence stores,
  or multi-Runtime processes.
- Sustained steady-state load over minutes; scenarios are bursts, so
  thermal, GC-tenuring, and fragmentation effects over time are out of
  scope.

## Unit tests

```bash
python3 -m unittest benchmarks.aither.capacity.test_capacity_benchmark
```

These cover the orchestrator's parsing and report rendering only; they do
not assert performance numbers.
