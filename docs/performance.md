# Performance measurements

## Resident Aitherons

The following measurements were collected on Windows with Lua 5.5.1 using the
resident-capacity benchmark's predecessor workload (the since-removed
`agent_scale.lua`). They are kept as a historical baseline; re-measure with
the current runner below before comparing. A deterministic synthetic
provider avoids model latency and measures the Runtime's retained Lua heap after garbage collection.

| Scenario | Aitherons | Retained Lua heap | Average per Aitheron |
| --- | ---: | ---: | ---: |
| Empty history, no instructions | 1,000 | 254.5 KiB | 261 B |
| Empty history, no instructions | 10,000 | 2,599.6 KiB | 266 B |
| Empty history, no instructions | 20,000 | 5,242.2 KiB | 268 B |
| Unique 256-character instructions | 1,000 | 537.3 KiB | 550 B |
| Unique 256-character instructions | 10,000 | 5,596.6 KiB | 573 B |
| Unique 256-character instructions | 20,000 | 11,247.0 KiB | 576 B |
| One short chat turn each | 1,000 | 483.7 KiB | 495 B |
| One short chat turn each | 10,000 | 5,187.7 KiB | 531 B |
| One short chat turn each | 20,000 | 10,429.0 KiB | 534 B |

Re-measure the matrix from the repository root with the current
resident-capacity runner (each scale runs in its own process; profiles
`empty`, `instructions`, and `history_one_turn` correspond to the scenarios
above):

```powershell
python .\benchmarks\aither\resident_capacity_orchestrator.py `
  --scales 1000 10000 20000 `
  --profiles empty instructions history_one_turn --paths lua
```

Output is written to `benchmarks/results/resident/<run-id>/` as
`results.json`, `results.csv`, and `report.md`, with `environment.json`
recording the machine and configuration.

These results measure Lua GC heap only. They exclude native allocations,
provider/model memory, and active network requests. Instructions are unique per
Aitheron and include its ID; the history case contains one short turn. This is a
reproducible baseline, not a supported capacity guarantee. The current
runner also records process memory by benchmark phase, but does not attribute
native bytes per Aitheron or provide a process-memory budget. Representative
long histories and end-to-end provider concurrency remain outside this baseline
and are tracked in [#62](https://github.com/watashi-00/Aither/issues/62).

See [concurrency and scale](concurrency.md) for the scheduler prototype's
separate synthetic baseline and measurement limits. The scheduler burst-queue
profile that used to be recorded alongside these numbers was part of the
removed unified runner; the capacity characterization below replaces it for
the current worker-pool path, and the older scheduler figures in the
concurrency guide remain historical. End-to-end model benchmarks are
described in [benchmarks/README.md](../benchmarks/README.md); they are not
cold-start measurements.

Note that the historical heap table above no longer matches the current
Runtime: the capacity run below measured 36.2 MiB retained Lua heap for
20,000 residents with unique instructions, against 11.0 MiB in the
historical table. Resident state grew with the agent-loop, observability,
and context-budget work after that baseline. Size residents from a fresh
run, not from the historical table.

## Capacity characterization: RSS, latency, throughput, saturation

Measured 2026-12-19 (UTC) with the capacity harness in
[benchmarks/aither/capacity](../benchmarks/aither/capacity/README.md),
which documents the full methodology. This run re-measured the issue
#186 baseline and added the issue #105 scenarios: worker scale to 256,
long slow streams, owner-thread polling CPU, and idle/busy worker-pool
RSS. Environment: shared Linux VM (Ubuntu 24.04.5, kernel
7.0.0-58-generic, glibc 2.39), AMD EPYC 9D25 with 4 vCPUs visible and
8 GiB RAM, load average about 0.8 at the start of the run, Lua 5.5.1,
native transport built in Release mode (GCC 13.3, system OpenSSL
3.0.13), Python 3.12.3 orchestrator, open-file soft limit 4096, Runtime
at commit `f88078a` plus the harness and worker-cap changes measured
here. Short load scenarios ran three times; tables report the median
run, and latency percentiles are within one run. Resident RSS,
long-stream, and worker-pool RSS scenarios ran once. Repeat-to-repeat
throughput spread was under about 5 percent up to 64 workers and
20 to 30 percent in the 128/256-worker short bursts, where the burst
is over in a few hundred milliseconds and submit/connect work on the
owner thread and the Python loopback server is part of the measured
ceiling. These are measurements of that shared VM, not a supported
capacity guarantee and not comparable to bare-metal or Windows numbers
without re-measuring.

Reproduce from the repository root, after building the native runtime:

```bash
python3 benchmarks/aither/capacity/capacity_benchmark.py
```

Two provider paths are used, both deterministic and offline. Synchronous
scenarios run against the in-process fake providers. Worker-pool
scenarios cannot use the fake chat provider, which declares
`supports_worker_transport = false`; they run the real scheduler and
native worker pool through the Ollama adapter against a controlled
loopback HTTP server with constant provider delay. That measures
queueing, sockets, HTTP parsing, backpressure, and cancellation with
provider latency held constant. It does not measure model inference,
hosted-provider quotas, TLS, or non-loopback networking.

### Process RSS by resident count

RSS is the Lua child process only, sampled at a barrier after creation
and garbage collection; peak RSS is sampled every 5 ms. It includes the
interpreter, native transport, OpenSSL, and allocator retention, and
excludes any SDK host process and provider/model memory.

| Residents | Profile | RSS at barrier (MiB) | Peak RSS (MiB) | Retained Lua heap (MiB) |
| ---: | --- | ---: | ---: | ---: |
| 0 | Unique instructions | 5.4 | 5.4 | 0.79 |
| 1,000 | Unique instructions | 7.1 | 7.1 | 2.55 |
| 10,000 | Unique instructions | 24.6 | 24.6 | 18.46 |
| 20,000 | Unique instructions | 45.3 | 45.3 | 36.19 |
| 10,000 | Instructions plus one history turn | 56.9 | 57.0 | 23.92 |

Between 0 and 20,000 instruction residents, RSS grows by about
2.0 KiB per resident and retained heap by about 1.8 KiB per resident,
roughly double the 2026-12-17 run (1.0 and 0.87 KiB). Resident state
grew with the agent-loop, observability, and context-budget work; the
shape is unchanged, the constant is not. The history row again shows
allocator retention: after 10,000 chat turns and a full garbage
collection, retained heap is 23.9 MiB but RSS stays at 56.9 MiB,
because the process allocator does not return all freed arenas to the
operating system. Budget process memory from RSS, not from Lua heap
alone.

### Synchronous mixed load (fake providers)

Cycles of 4 chat, 2 streaming, 1 host-tool loop, and 1 retrieval against
a 1,000-document in-memory corpus (64 dimensions, indexed in 0.41 s CPU),
on one owner thread with zero simulated provider latency. Per-operation
latency is the median batch mean over 30 batches of 20 cycles, in CPU
time; percentiles are over batches, because single-operation clock
overhead is the same order as one fake-provider operation.

| Operation | Operations | p50 (us/op) | p95 (us/op) | p99 (us/op) |
| --- | ---: | ---: | ---: | ---: |
| Chat | 2,400 | 79.8 | 129.4 | 130.4 |
| Streaming first delta | 1,200 | 72.6 | 105.1 | 105.5 |
| Streaming total | 1,200 | 98.3 | 134.6 | 151.4 |
| Chat with host-tool loop | 600 | 68.2 | 110.5 | 137.2 |
| Retrieval, limit 5 | 600 | 2,509 | 3,044 | 3,264 |

Mixed throughput was 3,109 operations per CPU second at 10.8 MiB peak
RSS. Retrieval dominates: the in-memory vector store scans every document
vector, so its cost grows with corpus size times dimensions
(1,000 x 64 here). An external vector store moves that scan out of the
Runtime; this number characterizes the in-memory store, not retrieval
through a hosted store.

### Worker-pool saturation

Concurrent Aitheron chat streams against the controlled loopback
provider at a constant 50 ms delay, 4 response chunks. Latency is submit
to first delta / terminal completion on the native monotonic clock
(1 ms resolution). The owner thread busy-polls `poll_executions()`, as
the pull-based API requires; that CPU cost is included, and the process
CPU column shows it: about one full core in every busy-poll row,
independent of worker count.

| Workers | Concurrency | Throughput (req/s) | First delta p50/p95/p99 (ms) | Total p50/p95/p99 (ms) | Peak pool queued | Queue wait avg/max (ms) | Process CPU (cores) | Peak RSS (MiB) |
| ---: | ---: | ---: | --- | --- | ---: | --- | ---: | ---: |
| 4 | 1 | 18.9 | 53/53/53 | 53/53/53 | 1 | 0.0/0 | 1.04 | 5.8 |
| 4 | 4 | 72.7 | 53/53/53 | 53/54/54 | 1 | 0.0/0 | 1.03 | 5.6 |
| 4 | 8 | 74.1 | 54/107/107 | 55/107/107 | 4 | 26.1/54 | 1.03 | 5.7 |
| 4 | 16 | 74.4 | 108/214/214 | 109/214/214 | 12 | 79.5/160 | 1.01 | 5.9 |
| 4 | 32 | 76.6 | 209/416/417 | 210/417/417 | 28 | 180.3/360 | 1.02 | 6.3 |
| 4 | 64 | 77.0 | 416/825/830 | 416/825/830 | 60 | 385.2/770 | 1.02 | 8.9 |
| 1 | 32 | 19.4 | 826/1,600/1,651 | 827/1,600/1,652 | 31 | 798.7/1,597 | 0.98 | 6.1 |
| 2 | 32 | 38.6 | 415/826/827 | 416/827/827 | 30 | 386.4/772 | 1.01 | 6.1 |
| 8 | 32 | 147.5 | 109/215/217 | 110/215/217 | 24 | 78.5/159 | 1.03 | 6.3 |
| 4 | 32, plus 10,000 idle residents | 76.7 | 208/413/415 | 209/414/416 | 28 | 179.7/359 | 1.02 | 59.7 |
| 16 | 64 | 288.3 | 113/219/221 | 115/220/221 | 48 | 78.9/163 | 1.04 | 9.1 |
| 16 | 128 | 300.5 | 220/417/423 | 221/417/424 | 112 | 177.1/357 | 1.05 | 11.3 |
| 32 | 64 | 496.1 | 65/124/125 | 68/126/127 | 32 | 26.4/57 | 1.08 | 9.5 |
| 32 | 128 | 450.7 | 127/271/278 | 129/278/279 | 96 | 83.5/174 | 0.89 | 11.5 |
| 64 | 64 | 800.0 | 64/74/75 | 68/76/77 | 0 | 0.4/1 | 1.21 | 9.8 |
| 64 | 128 | 831.2 | 74/144/147 | 81/149/151 | 64 | 27.8/65 | 1.11 | 12.0 |
| 128 | 128 | 1,153.2 | 81/93/98 | 93/107/107 | 0 | 0.2/2 | 1.11 | 12.9 |
| 128 | 256 | 1,108.2 | 108/204/207 | 121/225/225 | 128 | 30.6/87 | 0.94 | 14.7 |
| 256 | 256 | 892.0 | 135/271/275 | 171/272/277 | 0 | 0.2/2 | 0.90 | 16.4 |

The saturation point is the worker count, as designed: at 4 workers and
50 ms provider delay, throughput plateaus at about 75 req/s (the
workers-over-delay ceiling is 80 req/s; the difference is per-request
connect, HTTP, and polling overhead, about 3 ms at concurrency 1).
Concurrency past the worker count does not add throughput; it queues in
the native pool (`pool_queued` peaks at concurrency minus workers) and
latency grows linearly with queue position. Raising `max_in_flight`
without raising `worker_count` therefore buys queue depth, not I/O
capacity. Throughput scales with workers at fixed concurrency
(19.4 / 38.6 / 76.6 / 147.5 req/s at 1 / 2 / 4 / 8 workers, 32
concurrent) and keeps scaling to 128 workers in short bursts
(800 req/s at 64 workers, about 1,100 req/s at 128). At 256 workers
the same burst is slower than at 128 (892 against 1,108 req/s at 256
concurrent, with 20 to 30 percent repeat spread): past roughly 128
simultaneous short requests, the ceiling in this harness is owner-thread
submit/delta processing plus the loopback server's accept and thread
spawn, not worker threads. More workers than simultaneous streams buys
nothing for short requests. Idle residents do not change throughput at
this scale; 10,000 of them add about 54 MiB peak RSS in the active
process at the current resident size.

A streaming shape with the first chunk after 20 ms and nine more chunks
10 ms apart, at 4 workers and 16 concurrent, measured 35.2 req/s with
first-delta p50/p95/p99 of 136/363/363 ms and total 229/454/454 ms:
first-token latency under saturation is queue wait plus time to first
chunk, not a separate streaming cost.

### Long slow streams: a stream holds its worker

First chunk after 100 ms, then one chunk every 500 ms for 10 s
(21 chunks, about 10.1 s per stream). This is the shape where a worker
pool and multiplexed I/O differ: the stream occupies its worker for the
whole response while receiving two chunks per second. Aggregate
chunks/s is delivered delta events over the batch makespan. Process CPU
is child-process CPU time over the collect loop, in cores.

| Workers | Concurrency | Poll interval (ms) | Makespan (s) | Aggregate chunks/s | First delta p50/p95/p99 (ms) | Total p50/p95/p99 (ms) | Peak pool queued | Process CPU (cores) | Poll iterations/s | Peak RSS (MiB) |
| ---: | ---: | ---: | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: |
| 4 | 8 | 0 | 20.2 | 8.3 | 102/10,213/10,213 | 10,111/20,221/20,221 | 4 | 1.00 | 92,540 | 6.0 |
| 8 | 8 | 0 | 10.1 | 16.6 | 103/103/103 | 10,110/10,111/10,111 | 4 | 0.98 | 95,699 | 6.0 |
| 8 | 16 | 0 | 20.2 | 16.6 | 104/10,215/10,215 | 10,113/20,219/20,219 | 8 | 1.00 | 85,166 | 6.3 |
| 16 | 16 | 0 | 10.1 | 33.2 | 104/106/106 | 10,111/10,113/10,113 | 1 | 1.00 | 84,729 | 6.6 |
| 8 | 32 | 0 | 40.4 | 16.6 | 10,215/30,432/30,432 | 20,222/40,438/40,438 | 24 | 1.00 | 74,376 | 6.5 |
| 16 | 32 | 0 | 20.2 | 33.2 | 107/10,216/10,216 | 10,113/20,219/20,219 | 19 | 1.00 | 73,416 | 8.2 |
| 32 | 32 | 0 | 10.1 | 66.3 | 107/111/111 | 10,136/10,140/10,140 | 4 | 1.00 | 69,703 | 8.5 |
| 16 | 64 | 0 | 40.5 | 33.2 | 10,223/30,442/30,443 | 20,229/40,448/40,448 | 48 | 1.00 | 59,279 | 9.1 |
| 32 | 64 | 0 | 20.2 | 66.4 | 112/10,225/10,226 | 10,117/20,229/20,233 | 32 | 1.00 | 54,650 | 9.4 |
| 64 | 64 | 0 | 10.1 | 132.7 | 112/119/120 | 10,117/10,124/10,124 | 0 | 1.00 | 50,801 | 9.8 |
| 32 | 32 | 1 | 10.1 | 66.4 | 108/111/111 | 10,120/10,125/10,125 | 3 | 0.05 | 891 | 8.6 |
| 32 | 32 | 5 | 10.1 | 66.4 | 112/118/118 | 10,125/10,125/10,125 | 2 | 0.02 | 193 | 8.6 |

Aggregate throughput is exactly the worker count times the per-stream
chunk rate (about 2.07 chunks/s per stream): 8.3 chunks/s at 4 workers,
33.2 at 16, 66.4 at 32, 132.7 at 64, regardless of how much concurrency
queues behind them. When concurrency exceeds workers, first-delta p95
jumps by whole stream durations (10.2 s, 20.2 s, 30.4 s): queued streams
have not started at all, they are not progressing slowly. When workers
cover the concurrency, first-delta p95 stays at 103 to 119 ms. There is
no partial-progress regime to rescue with multiplexing at these counts;
the only question is how many simultaneous streams one Runtime must
hold, and that is `worker_count`.

Busy-polling is the dominant CPU cost in every row: 1.00 core and
51,000 to 96,000 poll iterations per second while workers wait on
sockets, delivering two chunks per second per stream. Sleeping 1 ms
between polls drops process CPU to 0.05 cores and 5 ms to 0.02 cores,
with identical aggregate chunks/s and first-delta p95 within 7 ms.
That cost is the pull-based polling API, not the transport: a
multiplexed backend behind the same busy-poll loop would burn the same
core. A blocking-wait or poll-interval API is a separate decision from
transport multiplexing and is tracked in
[#245](https://github.com/watashi-00/Aither/issues/245).

### Worker-pool RSS by worker count

RSS at a barrier before the pool exists and with the pool created and
idle after one short stream per worker, so every worker's stack and
socket buffers have been touched. Busy-pool RSS is the peak RSS column
of the long-stream table (9.8 MiB at 64 workers and 64 concurrent
streams). VmSize includes reserved thread stacks and per-thread
allocator arenas; it is virtual size, not resident memory.

| Workers | RSS before pool (MiB) | RSS pool idle (MiB) | Peak RSS (MiB) | Threads idle | VmSize idle (MiB) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 5.4 | 6.8 | 6.8 | 5 | 300.3 |
| 16 | 5.4 | 7.0 | 7.0 | 17 | 1,164.5 |
| 64 | 5.5 | 8.3 | 8.3 | 65 | 2,509.1 |
| 128 | 5.3 | 12.7 | 12.7 | 129 | 3,025.2 |
| 256 | 5.6 | 15.6 | 15.7 | 257 | 4,051.1 |

Idle-after-use RSS grows by about 35 KiB per worker across the range:
a 256-worker pool idles at 15.6 MiB total process RSS, about 10 MiB
over the no-pool process. Virtual size is the number to watch in
constrained address spaces: about 4.0 GiB of VmSize at 256 workers on
glibc, mostly reserved stacks and allocator arenas that are never
resident. Hosts with virtual-memory limits should size `worker_count`
against that, not against RSS.

### Decision: bounded worker pool, larger cap, no multiplexed transport

Issue #105 asked whether provider I/O multiplexing (epoll/IOCP/kqueue
behind one driver) is justified over the fixed worker pool. The
decision criteria were set before this run: multiplexing is justified
only if worker threads show a cost threads cannot fix, such as RSS or
CPU exploding with worker count, or a need for hundreds of simultaneous
streams past what a larger cap delivers. Neither appeared:

- Long-stream progress is bounded by `worker_count` exactly, and
  raising workers raises it linearly to at least 64 simultaneous
  10 s streams (132.7 chunks/s, first-delta p95 119 ms, 9.8 MiB peak
  RSS). A 256-worker pool holds 256 simultaneous streams at 15.6 MiB
  idle RSS. Hundreds of simultaneous streams are available from the
  pool; they do not require a multiplexed backend.
- Short-request throughput stops scaling with workers at about 128
  simultaneous requests in this harness because the owner thread and
  the loopback server become the ceiling. Multiplexing the transport
  would not move that ceiling; delta processing and history commits
  stay serialized on the owner thread by design.
- The one CPU cost that dominates is busy-polling `poll_executions()`
  at 1.00 core regardless of worker count, and it collapses to
  0.02 to 0.05 cores with a 1 to 5 ms poll interval at no measured
  latency cost. That is a polling-API decision
  ([#245](https://github.com/watashi-00/Aither/issues/245)), not a
  transport rewrite.

The adopted changes are the cheap ones the data supports: the
`worker_count` cap rises from 64 to 256 across the Lua Runtime, native
pool, Java builder, and service configuration, and the Runtime default
rises from `min(4, max_in_flight)` to `min(16, max_in_flight)`, because
the old default silently capped hosts that had already asked for more
in-flight work at 4 simultaneous streams, while 16 workers cost about
7 MiB total process RSS idle. `worker_count` is documented as the I/O
concurrency knob in [concurrency](concurrency.md): size it for
simultaneous provider streams, and use `provider_limits` for provider
quotas. The standalone service keeps its explicit default of 4 network
workers; operators raise `AITHER_SERVICE_WORKER_COUNT` up to the new
256 cap. Revisit multiplexing only with a measured workload that needs
more than 256 simultaneous streams in one Runtime, or where thread
virtual size, not RSS, is the binding constraint.

### Overload, backpressure, and recovery

With 4 workers, `max_in_flight` 8, `max_queued` 8, and 32 submissions at
200 ms provider delay, exactly 16 were accepted (8 in flight, of which 4
queued in the native pool, plus 8 scheduler-queued) and 16 were rejected
immediately with `QUEUE_FULL`. No submission was silently dropped or
held past the configured bounds. Accepted latency p50/p95/p99 was
406/811/811 ms and the burst drained in 811 ms. A probe of 4 concurrent
requests at 50 ms delay measured p50 53 ms before the burst and 53 ms
immediately after it drained; retained Lua heap was 0.84 MiB before and
0.87 MiB after, and pool diagnostics returned to `workers_busy` 0 and
`pool_queued` 0. On this run, overload left no leaked executions and no
measurable latency or heap residue. The standalone HTTP service has its
own active-request limit and returns `503 service_busy` past it; that
surface was not measured here. See [service](service.md).

### Cancellation cost

Cancelling executions against a 5 s provider delay, 4 workers, 5 rounds
of 16 queued plus 4 in flight per round. Time is from
`cancel_execution` to the `CANCELLED` completion at 1 ms clock
resolution, so values at or below 1 ms are resolution-bound.

| Target | Samples | p50 (ms) | p95 (ms) | p99 (ms) | Max (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Queued in native pool | 80 | 0 | 1 | 1 | 1 |
| In flight on a worker | 20 | 0 | 1 | 1 | 1 |

The `cancel_execution` call itself cost p50 5 us and p95 50 us of CPU
time. Queued cancellations never open a provider connection. After the
cancellation rounds, a normal 4-concurrent probe at 50 ms delay completed
at p50 52 ms with all executions succeeding, and workers returned to
idle after every round: cancelled work does not strand workers or queue
slots in this scenario.

### Limits of this characterization

- Bursts, not sustained load over minutes; thermal, fragmentation, and
  long-run GC effects are out of scope. Long-stream and worker-pool RSS
  scenarios ran once per shape; their provider delay is deterministic,
  but a single run does not bound machine noise.
- Loopback only, no TLS, no hosted provider, no model inference, no
  rate limits or quotas. TLS state per connection and WAN socket buffers
  would raise per-worker memory past the loopback figures.
- Lua child process only; Java/JNI and JavaScript SDK host overhead is
  not included. The loopback server is a Python threaded server in the
  orchestrator; at 128+ simultaneous short requests its accept and
  thread-spawn cost is part of the measured ceiling.
- Short instructions, one-turn histories, small payloads, and a
  1,000-document corpus; long histories and large payloads scale
  differently.
- Shared VM with other work running; absolute numbers move with machine
  load. The shapes (saturation at the worker count, linear queue
  latency, first-delta latency jumping by whole stream durations past
  the worker count, immediate `QUEUE_FULL` past the bounds, recovery to
  baseline, one core of busy-poll CPU) are the durable result.

## Java/JNI embedded capacity baseline

The following measurements were collected on Windows x86_64 with Lua 5.5.1,
JDK 17 (Temurin), and the Aither Java SDK embedded JNI Runtime. Each Aitheron
was created and a synchronous chat turn (chat) was executed against a
deterministic synthetic chat provider before the next resident was created,
representing a resident that is actively used rather than merely allocated.
The embedded Runtime was started with the default Lua state memory budget
(limits.max_memory_bytes = 67108864, 64 MiB).

| Scenario | Aitherons created | Aitherons fully functional | Limit reached |
|---|---:|---:|---:|
| One chat turn per resident (create + chat) | 150,000 | 98,082 | limit_exceeded: memory |

The embedded Runtime's host-tool dispatcher and Aitheron manager share the same
Lua state. Once the 64 MiB Lua state budget is exhausted, create_aitheron
returns limit_exceeded: memory. The exact ceiling varies with instruction
size, history length, and host configuration; 98,082 is the measured ceiling on
the CI-class Windows machine used, not a universal supported capacity.

Reproduce from the repository root:

```powershell
# Requires the bundled native build (build/native) and Java 17+.
cd sdks/aither-java
mvn -B -f runtime/pom.xml clean install
java --enable-native-access=ALL-UNNAMED 
  -cp "runtime\target\classes;runtime\target\test-classes" 
  CapacityProbe <target_aitheron_count> chat-each
```

The CapacityProbe harness lives under benchmark tooling and creates each
Aitheron, chats one turn, then proceeds to the next. It reports PASS when
every resident answers and FAIL with the count at which memory was
exhausted.

Do not treat 98,082 as a default limit or a cross-machine guarantee. It is a
machine-specific measurement of the embedded Runtime's Lua state on one Windows
x86_64 host with default limits.

## Differential benchmark: Spring AI and LangChain

Measured 2026-12-21 with the harness in
[benchmarks/differential](../benchmarks/differential/README.md), which
documents the full methodology. Environment: Ubuntu 26.04.1 LTS, kernel
7.0.0-48-generic, Intel i7-13620H (16 threads), 31 GiB RAM, OpenJDK
21.0.13.1, Python 3.14.4, Aither built from commit `7b078dd`. Two full
runs; the table reports the mean. Every contender held 10,000 resident
conversations with unique 256-character instructions and one seeded
turn, then ran 200 sequential and 640 concurrent turns at concurrency
64 against the same loopback OpenAI-compatible fake provider with a
fixed 50 ms turn delay. Provider request counts were identical
(10,841 per contender). Java contenders ran with `-Xms64m -Xmx512m`.

| Contender | Init (ms) | Create 10k residents (ms) | RSS init (MiB) | RSS with residents (MiB) | RSS delta/resident (B) | Heap delta/resident (B) | Seq p50/p95/p99 (ms) | Conc throughput (req/s) | Conc p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| Aither (Java SDK) | 146 | 4,643 | 70.6 | 207.8 | 14,388 | 418 | 51.4/52.0/52.5 | 418 | 67.2 |
| Spring AI 2.1.1 | 825 | 3,299 | 181.5 | 353.2 | 18,008 | 1,841 | 50.8/51.0/51.3 | 233 | 1,288 |
| LangChain4j 1.25.0 | 407 | 3,959 | 121.0 | 295.6 | 18,311 | 1,116 | 50.8/51.0/51.0 | 314 | 51.4 |
| LangChain (Python) | 86 | 11,086 | 105.8 | 151.4 | 4,781 | n/a | 51.7/52.4/52.6 | 793 | 99.8 |

Reading the numbers:

- Resident state retained in the managed heap is smallest in Aither
  (418 B of Java heap per resident; the Lua side retains a comparable
  few hundred bytes, see the resident measurements above), then
  LangChain4j (1,116 B), then Spring AI (1,841 B). LangChain Python has
  no comparable heap figure without distorting instrumentation; its
  RSS delta per resident is the smallest of the four.
- RSS delta per resident is dominated by allocator and JVM heap
  expansion during the seeding churn, not by retained state, and it
  varied by up to about 20 percent between runs for the JVM contenders.
  Budget from RSS with residents loaded, not from the delta alone.
  Absolute RSS with 10,000 residents was lowest for LangChain Python
  (151.4 MiB), then Aither (207.8 MiB), LangChain4j (295.6 MiB), and
  Spring AI (353.2 MiB). LangChain Python is a different stack; its
  RSS is a Python process, not a JVM.
- Sequential turn overhead above the 50 ms provider delay is about
  0.8 ms for Spring AI and LangChain4j, 1.4 ms for Aither, whose turn
  crosses JNI into the Lua Runtime and streams the response, and
  1.7 ms for LangChain Python.
- Concurrent throughput at concurrency 64 was highest for LangChain
  Python, then Aither, then LangChain4j, then Spring AI, whose p95 of
  about 1.3 s shows queueing inside its default HTTP client
  configuration. These are default configurations; tuning connection
  pools changes this row.
- Creating and seeding 10,000 residents was fastest in Spring AI and
  slowest in LangChain Python, whose default HTTP connection limits
  throttle the seeding phase. Resident creation alone, without the
  seeded turn, took about 0.17 s in Aither; the rest is seeded-turn
  work serialized on the Lua owner thread (about 0.42 ms of owner CPU
  per turn for request preparation, stream parsing, and history
  commit), where the JVM contenders prepare turns in parallel on
  their HTTP client threads.

This measures resident-state cost and per-turn overhead against a fake
loopback provider. It does not measure model quality, hosted-provider
latency, TLS, streaming, tool calling, retrieval, persistence, or long
histories. Reproduce with one command from the repository root:

```bash
python3 benchmarks/differential/run.py
```

## Owner-thread queue, counted transport keys, and resident memory decomposition

Recorded 2026-12-26 for the #258 decision gate in #358. The
differential table above is unchanged: it remains the 2026-12-21
measurement, and no number in this section replaces it. A clean
rerun still requires an idle machine with the same harness,
competitor configurations, and protocol; measurements taken on a
shared or busy machine are labelled as such where they appear and
are not published as the differential table.

### Counted baseline for one seeded turn (issue #258)

String keys transported per seeded turn in the differential shape
(unique 256-character instructions, one seed message, streaming
reply with usage), counted in the code paths and, for the wait
result, asserted by `tests/runtime/lua/runtime/perf_budget_test.lua`:

| Boundary | String keys | Shape |
| --- | ---: | --- |
| Java SDK to shim (`submit_aitheron_chat_stream`) | 2 | message `role`, `content`; empty options object no longer transported |
| Shim to Lua | 2 | same message table; arguments array shares one metatable |
| Lua to provider JSON | 9 | `model`, `messages`, `stream`, `stream_options.include_usage`, two messages with `role` and `content` |
| Provider response JSON to Lua | 20 | two streaming chunks, including `usage` with three token fields |
| Lua to Java SDK (`wait_executions` result) | 37 | `requests`, `cancellations`, `completions`, `stream_events`, one completion, delta and completed stream events |

Of the 37 keys crossing back to the SDK, the response subtree
(9 keys: `message`, `model`, `finish_reason`, `usage`, message
`role` and `content`, three token fields) crosses twice, once in
the completion result and once in the completed stream event. The
Java coordinator reads only the completion and checks whether
`stream_events` is non-empty. The completed stream event is part
of the Lua `poll_executions` contract and is covered by tests, so
removing the duplication is a contract decision, not a local
optimization. Each empty wait additionally returns the four
top-level keys with empty arrays.

### Where the owner-thread queue binds

Seeding is owner-bound. In the 2026-12-21 run, creating and
seeding 10,000 residents took 4,643 ms and creation alone about
170 ms, so seeded turns completed at roughly 2,200 per second.
The provider ceiling at concurrency 64 and 5 ms seed delay is
12,800 per second, so neither the provider nor the worker count
binds seeding; the owner thread does, at about 0.42 to 0.45 ms of
owner CPU per seeded turn for submit conversion, history body
copies, payload build and JSON encode, stream parsing and JSON
decode, history commit, and completion conversion. Phase proxies
measured on a shared Linux VM (4 vCPUs, load average 1.9 to 3.5,
Lua 5.5.1, not comparable to the differential machine): JSON
encode of the seeded payload 43 to 45 us, JSON decode of the two
response chunks 90 to 104 us, synchronous seeded turn against an
in-process fake provider 58 to 69 us, asynchronous submit call
about 35 to 41 us. The remainder is scheduler, transport, SSE
parsing, observability, and boundary conversion work on the same
thread.

Concurrent turns at concurrency 64 and 50 ms provider delay are
not explained by either ceiling: the provider ceiling is
1,280 req/s and the owner ceiling at 0.45 ms per turn is about
2,200 req/s, against 418 req/s measured. One mechanism in that
gap was reproduced and fixed: a scheduler slot frees when the
stream completes on the owner thread, but the native transport
task stays active until the worker observes EOF or the stream
close cancellation, and blocking socket waits observed
cancellation only at the operation timeout. The native pool was
sized at exactly `max_in_flight` tasks, so sustained replacement
executions could fail with transport `QUEUE_FULL` even though the
scheduler accepted them within its bounds (reproduced from Lua at
concurrency 32 and 64 with the differential shape). The pool now
holds twice `max_in_flight` tasks, bounding started plus
completing overlap while `worker_count` still bounds parallelism,
and blocking receive and TLS waits run in 100 ms slices so
cancellation is observed promptly. On the differential machine
itself (2026-12-26, desktop in use, load average about 0.5, so
labelled measurements only), the same Lua probe at concurrency 64
failed before the fix with `QUEUE_FULL` after 144 submitted and
80 completed turns once the fake provider could accept fast
enough, and completed 640 seed plus 640 concurrent turns after it.

The rest of the concurrent gap is mostly the fake provider, not
the Runtime. Aither opens one connection per turn and sends
`Connection: close`, while the differential fake provider is a
Python `ThreadingHTTPServer` with the default listen backlog of
5. At concurrency 64 the accept queue overflows and connection
attempts wait on TCP retransmission, which shows up as a latency
tail near one second. In the labelled probe above, raising only
the scratch fake provider backlog to 512 moved the seed wave from
190 to 3,879 turns per second and the 50 ms wave from 278 to
1,131 req/s with p95 latency from 1,064 ms to 77 ms, close to the
1,280 req/s provider ceiling. The differential harness is
unchanged, so its concurrent row still measures this interaction
for every contender; contenders with connection pooling open far
fewer connections and see less of it. A clean differential rerun
on an idle machine is still required before replacing the table,
and connection reuse in the transport is the Runtime-side change
that would remove the interaction entirely.

### Resident memory, summed across Java, Lua, and native

Per seeded resident in the differential shape:

| Layer | Bytes per resident | Source |
| --- | ---: | --- |
| Java heap delta | 418 | Differential run, 2026-12-21 |
| Lua retained heap delta | 1,352 | Lua probe at 10,000 residents, identical across three runs; instructions plus one history turn after full collection |
| Retained managed total | 1,770 | Sum of the two rows above |
| RSS delta in the differential run | 14,388 | Differential run, 2026-12-21 |
| Residual RSS delta | about 12,600 | RSS delta minus retained managed total: JVM heap expansion, allocator retention, and native churn during seeding, not retained state |

The Lua-only process agrees with that reading: RSS delta per
seeded resident measured 2,339 to 2,374 B on the shared VM above,
against 1,352 B of retained Lua heap, so roughly 1,000 B per
resident is allocator retention and native state in the Lua
process. Instructions are retained twice, once in the Java
`AitheronConfig` and once in the Lua resident, which is part of
both heap rows. Budget resident memory from RSS with residents
loaded, and treat the RSS delta as a seeding-churn figure, not a
retained-state figure.

### Decision on #258 for 1.0.0

The full enum-code and bitfield transport rewrite in #258 is
deferred past 1.0.0. The counted baseline above is the cost being
carried: 2 keys in, 9 keys to the provider, 20 keys back from the
provider, and 37 keys to the SDK per seeded turn, with the
response subtree duplicated. The slices that do not change any
contract landed instead: shared array metatables in the shim, the
filesystem module, and Lua; empty options no longer transported
from the Java SDK; native pool headroom and sliced cancellation
waits. Deterministic budgets gate the counted quantities in CI
(`perf_budget_test.lua`: wait-result keys, retained Lua heap per
seeded resident at most 1,500 B, pool headroom), because timing
thresholds on shared runners flake.

Deferral does not force a 2.0.0 for the internal work: the shim
transport and the Lua records are internal, versioned and deployed
with the SDKs, so enum codes and present-fields-only records can
land in 1.x behind the frozen public API, with any transition
shim living only at the SDK edge. Only removing public
string-typed surface would need a major version. Revisit the full
rewrite when a clean idle-machine differential rerun shows
sequential overhead above 2 ms, concurrent throughput below the
JVM contenders, or the counted key budget in CI has to grow; any
of those means the transport shape, not queueing around it, is
the binding cost.
