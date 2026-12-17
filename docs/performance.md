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
Runtime: the capacity run below measured 18.0 MiB retained Lua heap for
20,000 residents with unique instructions, against 11.0 MiB in the
historical table, and the current resident-capacity runner agrees with the
new figure on the same machine. Size residents from a fresh run, not from
the historical table.

## Capacity characterization: RSS, latency, throughput, saturation

Measured 2026-12-17 (UTC) with the capacity harness in
[benchmarks/aither/capacity](../benchmarks/aither/capacity/README.md),
which documents the full methodology. Environment: shared Linux VM
(Ubuntu 24.04.5, kernel 7.0.0-57-generic, glibc 2.39), AMD EPYC 9D64 with
4 vCPUs visible and 8 GiB RAM, load average about 2.3 from other work on
the VM at the start of the run, Lua 5.5.1, native transport built in
Release mode (GCC 13.3, system OpenSSL 3.0.13), Python 3.12.3
orchestrator, Runtime at commit `33abf0f` plus the harness. Load
scenarios ran three times; tables report the median run, and latency
percentiles are within one run. Repeat-to-repeat throughput varied by
about 5 percent. These are measurements of that shared VM, not a
supported capacity guarantee and not comparable to bare-metal or Windows
numbers without re-measuring.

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
| 0 | Unique instructions | 4.9 | 4.9 | 0.60 |
| 1,000 | Unique instructions | 5.9 | 5.9 | 1.44 |
| 10,000 | Unique instructions | 15.6 | 15.6 | 9.42 |
| 20,000 | Unique instructions | 25.5 | 25.5 | 18.04 |
| 10,000 | Instructions plus one history turn | 35.3 | 35.4 | 13.32 |

Between 0 and 20,000 instruction residents, RSS grows by about
1.0 KiB per resident and retained heap by about 0.87 KiB per resident.
The history row shows allocator retention: after 10,000 chat turns and a
full garbage collection, retained heap is 13.3 MiB but RSS stays at
35.3 MiB, because the process allocator does not return all freed arenas
to the operating system. Budget process memory from RSS, not from Lua
heap alone.

### Synchronous mixed load (fake providers)

Cycles of 4 chat, 2 streaming, 1 host-tool loop, and 1 retrieval against
a 1,000-document in-memory corpus (64 dimensions, indexed in 0.48 s CPU),
on one owner thread with zero simulated provider latency. Per-operation
latency is the median batch mean over 30 batches of 20 cycles, in CPU
time; percentiles are over batches, because single-operation clock
overhead is the same order as one fake-provider operation.

| Operation | Operations | p50 (us/op) | p95 (us/op) | p99 (us/op) |
| --- | ---: | ---: | ---: | ---: |
| Chat | 2,400 | 69.9 | 99.7 | 116.0 |
| Streaming first delta | 1,200 | 54.6 | 77.3 | 78.3 |
| Streaming total | 1,200 | 69.4 | 95.7 | 119.2 |
| Chat with host-tool loop | 600 | 65.1 | 95.1 | 104.3 |
| Retrieval, limit 5 | 600 | 2,694 | 3,468 | 3,724 |

Mixed throughput was 3,022 operations per CPU second at 9.9 MiB peak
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
the pull-based API requires; that CPU cost is included.

| Workers | Concurrency | Throughput (req/s) | First delta p50/p95/p99 (ms) | Total p50/p95/p99 (ms) | Peak pool queued | Queue wait avg/max (ms) | Peak RSS (MiB) |
| ---: | ---: | ---: | --- | --- | ---: | --- | ---: |
| 4 | 1 | 18.9 | 53/53/53 | 53/53/53 | 1 | 0/0 | 5.4 |
| 4 | 4 | 72.7 | 53/54/54 | 54/55/55 | 2 | 0/0 | 5.3 |
| 4 | 8 | 73.4 | 55/108/108 | 56/108/108 | 4 | 26.7/54 | 6.1 |
| 4 | 16 | 74.8 | 108/214/214 | 111/214/214 | 12 | 78.8/160 | 5.5 |
| 4 | 32 | 75.8 | 210/419/420 | 211/420/421 | 28 | 181.4/366 | 5.9 |
| 4 | 64 | 74.3 | 434/854/860 | 434/855/860 | 60 | 407.9/797 | 8.0 |
| 1 | 32 | 18.2 | 834/1,696/1,749 | 834/1,697/1,755 | 31 | 822.0/1,692 | 6.3 |
| 2 | 32 | 38.1 | 419/828/838 | 420/828/838 | 30 | 391.6/782 | 6.2 |
| 8 | 32 | 145.5 | 113/218/218 | 114/218/218 | 24 | 80.0/162 | 6.3 |
| 4 | 32, plus 10,000 idle residents | 75.8 | 213/421/422 | 214/421/422 | 28 | 182.2/366 | 31.7 |

The saturation point is the worker count, as designed: at 4 workers and
50 ms provider delay, throughput plateaus at about 75 req/s (the
workers-over-delay ceiling is 80 req/s; the difference is per-request
connect, HTTP, and polling overhead, about 3 ms at concurrency 1).
Concurrency past the worker count does not add throughput; it queues in
the native pool (`pool_queued` peaks at concurrency minus workers) and
latency grows linearly with queue position. Raising `max_in_flight`
without raising `worker_count` therefore buys queue depth, not I/O
capacity. Throughput scales with workers at fixed concurrency
(18.2 / 38.1 / 75.8 / 145.5 req/s at 1 / 2 / 4 / 8 workers) until CPU or
the provider becomes the limit, which this loopback setup does not
reach. Idle residents do not change throughput at this scale; 10,000 of
them add about 26 MiB peak RSS in the active process.

A streaming shape with the first chunk after 20 ms and nine more chunks
10 ms apart, at 4 workers and 16 concurrent, measured 34.6 req/s with
first-delta p50/p95/p99 of 139/368/368 ms and total 232/462/462 ms:
first-token latency under saturation is queue wait plus time to first
chunk, not a separate streaming cost.

### Overload, backpressure, and recovery

With 4 workers, `max_in_flight` 8, `max_queued` 8, and 32 submissions at
200 ms provider delay, exactly 16 were accepted (8 in flight, of which 4
queued in the native pool, plus 8 scheduler-queued) and 16 were rejected
immediately with `QUEUE_FULL`. No submission was silently dropped or
held past the configured bounds. Accepted latency p50/p95/p99 was
409/812/812 ms and the burst drained in 812 ms. A probe of 4 concurrent
requests at 50 ms delay measured p50 54 ms before the burst and 53 ms
immediately after it drained; retained Lua heap was 0.61 MiB before and
0.62 MiB after, and pool diagnostics returned to `workers_busy` 0 and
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
| Queued in native pool | 80 | 1 | 1 | 1 | 1 |
| In flight on a worker | 20 | 0 | 1 | 1 | 1 |

The `cancel_execution` call itself cost p50 7 us and p95 72 us of CPU
time. Queued cancellations never open a provider connection. After the
cancellation rounds, a normal 4-concurrent probe at 50 ms delay completed
at p50 53 ms with all executions succeeding, and workers returned to
idle after every round: cancelled work does not strand workers or queue
slots in this scenario.

### Limits of this characterization

- Bursts, not sustained load over minutes; thermal, fragmentation, and
  long-run GC effects are out of scope.
- Loopback only, no TLS, no hosted provider, no model inference, no
  rate limits or quotas.
- Lua child process only; Java/JNI and JavaScript SDK host overhead is
  not included.
- Short instructions, one-turn histories, small payloads, and a
  1,000-document corpus; long histories and large payloads scale
  differently.
- Shared VM with other work running; absolute numbers move with machine
  load. The shapes (saturation at the worker count, linear queue
  latency, immediate `QUEUE_FULL` past the bounds, recovery to baseline)
  are the durable result.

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

`powershell
# Requires the bundled native build (build/native) and Java 17+.
cd sdks/aither-java
mvn -B -f runtime/pom.xml clean install
java --enable-native-access=ALL-UNNAMED 
  -cp "runtime\target\classes;runtime\target\test-classes" 
  CapacityProbe <target_aitheron_count> chat-each
`

The CapacityProbe harness lives under benchmark tooling and creates each
Aitheron, chats one turn, then proceeds to the next. It reports PASS when
every resident answers and FAIL with the count at which memory was
exhausted.

Do not treat 98,082 as a default limit or a cross-machine guarantee. It is a
machine-specific measurement of the embedded Runtime's Lua state on one Windows
x86_64 host with default limits.
