# Aither and Python/LangChain metric comparability

The comparison target must be an equivalent workload, not simply two numbers
with similar names. LangChain is a Python framework and provider integration;
it does not expose the same Runtime, Aitheron Registry, native shim, or lifecycle
as Aither.

| Area | Metrics from the proposed list | Python/LangChain status | Comparison boundary |
|---|---|---|---|
| Initialization and lifecycle | `cold_start_ms`, `warm_start_ms`, provider/module initialization, shutdown | **Comparable with adapted definitions.** Measure Python process/import/client setup against Aither process/VM/provider setup. | There is no Python VM analogue for Lua VM creation. Split interpreter startup, imports, client construction, first request, and close; do not call all of them “runtime init.” Shutdown with an active stream still needs a controlled partial-stream shutdown test. |
| Memory | RSS baseline/runtime/peak, per-Aitheron/per-stream, managed heap, GC pauses/cycles | **Partly comparable.** The unified runner samples RSS/private bytes and CPU per benchmark process group; Aitheron/Scheduler Lua heap is also measured. | Use OS process metrics for RSS. Lua heap and Python `tracemalloc` are not equivalent or complete RSS measurements. Per-Aitheron/per-stream requires a defined equivalent object and identical retained state. |
| Aitheron management | create/destroy/lookup rates and p50/p95/p99; active/registered counts | **Aither-only measurements available; no direct LangChain equivalent.** | The suite records aggregate Aitheron creation CPU throughput and Lua GC heap for selected counts. It does not record create latency percentiles, destroy/lookup, or a LangChain comparison. LangChain has no matching persistent registry. |
| Execution and scheduler | task throughput/latency, queue wait, scheduler overhead, active/failed tasks, cancellation | **Aither scheduler prototype only; not comparable to current Runtime.** | The suite bursts deterministic fake requests through configured active and queued limits, recording scheduler/driver CPU throughput, simulated throughput, queue-wait and completion-latency p50/p95/p99, and Lua heap. The scheduler is not the provider transport; this does not measure real provider concurrency, sockets, TLS, or cancellation. |
| Streaming | open/first-delta/inter-delta/completion latency, deltas/s, active streams, close/cancel/error | **Partly measured for chat; not applicable to embeddings.** | The suite compares Aither Runtime, LangChain `ChatOllama`, and direct HTTPX streaming against one Ollama model. Chunks are not guaranteed tokens; LangChain's high-level `stream()` does not expose response-header timing, so stream-open is `n/a` for that client. Cancellation, concurrent streams, active-stream counts, and stream error rates remain unmeasured. |
| C shim and interoperability | ABI/FFI/JNI latency, value conversion, handle create/release, SDK init/operation | **Aither-specific.** | These measure Aither's C/JNI boundaries. Python/LangChain has no corresponding ABI path. A separate `ctypes`/extension microbenchmark could provide a generic Python-to-C control, not an equivalent LangChain metric. |
| System/resources | CPU, peak CPU, threads, context switches, handles/file descriptors, virtual memory, page faults, uptime, errors/crashes | **Process-level CPU, memory, thread, and available GPU metrics are captured separately; remaining metrics are not yet measured.** | The runner separates Python, Aither host, Lua workloads, Ollama, and background GPU processes. Windows GPU Engine/Process Memory counters are used by PID when available; NVIDIA device-wide totals remain a separate measurement. |
| Modules/extensions | discovery, manifest/dependency validation, module load/init/unload, module memory/failure | **Partly comparable.** | Python import timing and package/plugin loading can be measured, but LangChain has no universal equivalent to Aither's extension manifest and dependency lifecycle. Compare only a specified plugin-loading task. |

## Unified report and current measurements

`run_benchmarks.py` is the single entrypoint and emits one Markdown report with
separate sections for the benchmark areas above. It measures warm, sequential
single-text embedding latency for Aither's native C host, LangChain
`OllamaEmbeddings`, and direct HTTPX. It also measures serial chat streaming
through Aither's Runtime, LangChain `ChatOllama`, and direct HTTPX with matched
model and generation settings. The report distinguishes first-delta,
inter-delta, and completion timings and calls out metrics that the client API
does not expose.

The suite also records selected Aither host/runtime readiness and shutdown
phases, per-process resource samples for the runner, native hosts, Lua
workloads, and Ollama, system load context, system/model metadata, and vector
consistency. Existing Aitheron Registry and
standalone scheduler-prototype workloads run in the same suite, with their
Lua GC heap and aggregate CPU-time metrics. They are Aither-specific; the
scheduler results do not represent provider concurrency or an equivalent
LangChain API. The embedding measurement is an end-to-end provider workload,
not a concurrency or semantic-quality benchmark.

Areas not implemented in the current run remain labeled as not measured in
that same report. Future additions should extend this suite and report rather than introduce
separate commands or reports:

1. Decomposed Python process/import, provider initialization, warm-start, and
   shutdown timings.
2. Aitheron-object lifecycle after choosing the exact Python Agent abstraction.
3. Cancellation, concurrent streams, and stream error metrics.
4. Concurrent task throughput only after Aither exposes an integrated
   asynchronous Runtime API.
5. Extension/module loading only after choosing a specific Python plugin
   mechanism and matching dependency fixtures.
